defmodule Stateagent.Agent.ContextProjection do
  @moduledoc "Typed, versioned projection used by summary + working memory context."

  @enforce_keys [:version, :source_event_cursor]
  defstruct version: 0,
            source_event_cursor: nil,
            conversational_summary: "",
            objective: "",
            success_criteria: [],
            constraints: [],
            active_decisions: [],
            superseded_decisions: [],
            known_facts: [],
            delegated_work: %{"active" => [], "completed" => [], "blocked" => []},
            open_questions: [],
            next_actions: [],
            outcome_artifacts: [],
            sections: []

  @type t :: %__MODULE__{}
  @required_fields ~w(conversational_summary objective success_criteria constraints active_decisions superseded_decisions known_facts delegated_work open_questions next_actions outcome_artifacts)
  @plain_list_fields ~w(success_criteria constraints open_questions next_actions)a
  @sourced_fields ~w(active_decisions superseded_decisions known_facts outcome_artifacts)a
  @delegated_work_states ~w(active completed blocked)
  @confidence_levels ~w(low medium high)

  # `sections` is the free-form area: an ordered list of named
  # sections the integrator creates, renames, merges and retires for domain
  # structure that fits no fixed field. It is optional on input so projections
  # recorded before it existed still restore.

  # Byte and length caps enforced on integrator output. Lists are
  # expected most-important-first, so caps keep the head of each list.
  @caps %{
    summary_bytes: 1_500,
    objective_bytes: 500,
    list_entries: 12,
    superseded_entries: 6,
    delegated_entries: 8,
    entry_bytes: 400,
    sections: 8,
    section_entries: 8,
    section_name_bytes: 80
  }
  @ellipsis "…"

  def empty do
    %__MODULE__{version: 0, source_event_cursor: nil}
  end

  def build(attrs, version, cursor, allowed_source_ids)
      when is_map(attrs) and is_integer(version) and version > 0 and is_binary(cursor) do
    attrs = stringify_keys(attrs)

    with :ok <- validate_required_fields(attrs),
         :ok <- validate_string(attrs, "conversational_summary"),
         :ok <- validate_string(attrs, "objective"),
         :ok <- validate_plain_lists(attrs),
         :ok <- validate_sourced_entries(attrs),
         :ok <- validate_delegated_work(attrs),
         :ok <- validate_sections(attrs),
         :ok <- validate_sources(attrs, MapSet.new(allowed_source_ids)) do
      {:ok,
       %__MODULE__{
         version: version,
         source_event_cursor: cursor,
         conversational_summary: attrs["conversational_summary"],
         objective: attrs["objective"],
         success_criteria: attrs["success_criteria"],
         constraints: attrs["constraints"],
         active_decisions: attrs["active_decisions"],
         superseded_decisions: attrs["superseded_decisions"],
         known_facts: attrs["known_facts"],
         delegated_work: attrs["delegated_work"],
         open_questions: attrs["open_questions"],
         next_actions: attrs["next_actions"],
         outcome_artifacts: attrs["outcome_artifacts"],
         sections: Map.get(attrs, "sections", [])
       }}
    end
  end

  def build(_attrs, _version, _cursor, _allowed_source_ids), do: {:error, :invalid_projection}

  def restore(payload, allowed_source_ids) when is_map(payload) do
    payload = stringify_keys(payload)

    with version when is_integer(version) and version > 0 <- payload["version"],
         cursor when is_binary(cursor) <- payload["source_event_cursor"] do
      build(payload, version, cursor, allowed_source_ids)
    else
      _other -> {:error, :invalid_projection}
    end
  end

  def restore(_payload, _allowed_source_ids), do: {:error, :invalid_projection}

  @doc "The byte and length caps `cap/1` enforces."
  def caps, do: @caps

  @doc """
  Enforces the projection's byte and length caps on raw integrator attrs.

  Returns the capped attrs and a list of truncation records, one per field and
  kind (`"bytes"`, `"entries"` or `"entry_bytes"`), so a cap that changed the
  output is observable. `source_event_ids` are never truncated, so every kept
  entry keeps its provenance. Attrs with an unexpected shape pass through
  unchanged for `build/4` to reject.
  """
  def cap(attrs) when is_map(attrs) do
    attrs = stringify_keys(attrs)

    {attrs, truncations} =
      [
        {"conversational_summary", :string, @caps.summary_bytes},
        {"objective", :string, @caps.objective_bytes},
        {"success_criteria", :list, @caps.list_entries},
        {"constraints", :list, @caps.list_entries},
        {"active_decisions", :list, @caps.list_entries},
        {"superseded_decisions", :list, @caps.superseded_entries},
        {"known_facts", :list, @caps.list_entries},
        {"open_questions", :list, @caps.list_entries},
        {"next_actions", :list, @caps.list_entries},
        {"outcome_artifacts", :list, @caps.list_entries}
      ]
      |> Enum.reduce({attrs, []}, fn {field, kind, limit}, {acc, truncations} ->
        case Map.fetch(acc, field) do
          {:ok, value} ->
            {capped, records} = cap_field(field, kind, value, limit)
            {Map.put(acc, field, capped), truncations ++ records}

          :error ->
            {acc, truncations}
        end
      end)

    {attrs, truncations} = cap_delegated_work(attrs, truncations)
    cap_sections(attrs, truncations)
  end

  def cap(attrs), do: {attrs, []}

  defp cap_delegated_work(attrs, truncations) do
    case Map.fetch(attrs, "delegated_work") do
      {:ok, work} when is_map(work) ->
        {work, records} =
          Enum.reduce(@delegated_work_states, {work, []}, fn state, {acc, records} ->
            case Map.fetch(acc, state) do
              {:ok, value} ->
                {capped, new} =
                  cap_field("delegated_work.#{state}", :list, value, @caps.delegated_entries)

                {Map.put(acc, state, capped), records ++ new}

              :error ->
                {acc, records}
            end
          end)

        {Map.put(attrs, "delegated_work", work), truncations ++ records}

      _other ->
        {attrs, truncations}
    end
  end

  # Keeps the first `sections` sections (most important first), then caps each
  # kept section's name, entry count and entry bytes. Malformed sections pass
  # through for `build/4` to reject.
  defp cap_sections(attrs, truncations) do
    case Map.fetch(attrs, "sections") do
      {:ok, sections} when is_list(sections) ->
        count = length(sections)

        section_records =
          if count > @caps.sections,
            do: [truncation("sections", "entries", count, @caps.sections)],
            else: []

        {sections, records} =
          sections
          |> Enum.take(@caps.sections)
          |> Enum.map_reduce([], fn section, records ->
            {capped, new} = cap_section(section)
            {capped, records ++ new}
          end)

        {Map.put(attrs, "sections", sections), truncations ++ section_records ++ records}

      _other ->
        {attrs, truncations}
    end
  end

  defp cap_section(%{"name" => name} = section) when is_binary(name) do
    {name, name_records} =
      if byte_size(name) > @caps.section_name_bytes do
        capped = truncate(name, @caps.section_name_bytes)

        {capped,
         [
           truncation(
             "sections.#{capped}.name",
             "bytes",
             byte_size(name),
             @caps.section_name_bytes
           )
         ]}
      else
        {name, []}
      end

    section = Map.put(section, "name", name)

    case Map.fetch(section, "entries") do
      {:ok, entries} ->
        {entries, entry_records} =
          cap_field("sections.#{name}", :list, entries, @caps.section_entries)

        {Map.put(section, "entries", entries), name_records ++ entry_records}

      :error ->
        {section, name_records}
    end
  end

  defp cap_section(section), do: {section, []}

  defp cap_field(field, :string, value, limit) when is_binary(value) do
    if byte_size(value) > limit,
      do: {truncate(value, limit), [truncation(field, "bytes", byte_size(value), limit)]},
      else: {value, []}
  end

  defp cap_field(field, :list, value, limit) when is_list(value) do
    count = length(value)

    entry_records =
      if count > limit,
        do: [truncation(field, "entries", count, limit)],
        else: []

    {kept, truncated_entries} =
      value
      |> Enum.take(limit)
      |> Enum.map_reduce(0, fn entry, truncated ->
        capped = cap_entry(entry)
        {capped, if(capped == entry, do: truncated, else: truncated + 1)}
      end)

    byte_records =
      if truncated_entries > 0,
        do: [
          %{
            "field" => field,
            "kind" => "entry_bytes",
            "count" => truncated_entries,
            "limit" => @caps.entry_bytes
          }
        ],
        else: []

    {kept, entry_records ++ byte_records}
  end

  defp cap_field(_field, _kind, value, _limit), do: {value, []}

  defp cap_entry(entry) when is_binary(entry), do: cap_string(entry)

  defp cap_entry(entry) when is_map(entry) do
    Map.new(entry, fn
      {"source_event_ids", ids} -> {"source_event_ids", ids}
      {key, value} -> {key, cap_value(value)}
    end)
  end

  defp cap_entry(entry), do: entry

  defp cap_value(value) when is_binary(value), do: cap_string(value)

  defp cap_value(value) when is_list(value),
    do: value |> Enum.take(@caps.list_entries) |> Enum.map(&cap_value/1)

  defp cap_value(value) when is_map(value), do: Map.new(value, fn {k, v} -> {k, cap_value(v)} end)
  defp cap_value(value), do: value

  defp cap_string(value) when byte_size(value) > @caps.entry_bytes,
    do: truncate(value, @caps.entry_bytes)

  defp cap_string(value), do: value

  defp truncation(field, kind, original, limit),
    do: %{"field" => field, "kind" => kind, "original" => original, "limit" => limit}

  # Cuts to at most `limit` bytes on a UTF-8 boundary, ellipsis included.
  defp truncate(value, limit) do
    value
    |> binary_part(0, limit - byte_size(@ellipsis))
    |> valid_prefix()
    |> Kernel.<>(@ellipsis)
  end

  defp valid_prefix(binary) do
    if String.valid?(binary),
      do: binary,
      else: valid_prefix(binary_part(binary, 0, byte_size(binary) - 1))
  end

  def to_map(%__MODULE__{} = projection) do
    projection
    |> Map.from_struct()
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
  end

  defp validate_required_fields(attrs) do
    case Enum.find(@required_fields, &(not Map.has_key?(attrs, &1))) do
      nil -> :ok
      field -> {:error, {:missing_projection_field, field}}
    end
  end

  defp validate_string(attrs, key) do
    case Map.fetch(attrs, key) do
      {:ok, value} when is_binary(value) ->
        if non_empty_string?(value),
          do: :ok,
          else: {:error, {:invalid_projection_field, key}}

      _other ->
        {:error, {:invalid_projection_field, key}}
    end
  end

  defp validate_plain_lists(attrs) do
    Enum.reduce_while(@plain_list_fields, :ok, fn field, :ok ->
      value = Map.fetch!(attrs, to_string(field))

      if is_list(value) and Enum.all?(value, &non_empty_string?/1),
        do: {:cont, :ok},
        else: {:halt, {:error, {:invalid_projection_field, field}}}
    end)
  end

  defp validate_sourced_entries(attrs) do
    validators = [
      active_decisions: &valid_decision?/1,
      superseded_decisions: &valid_decision?/1,
      known_facts: &valid_fact?/1,
      outcome_artifacts: &valid_artifact?/1
    ]

    Enum.reduce_while(validators, :ok, fn {field, validator}, :ok ->
      value = Map.fetch!(attrs, to_string(field))

      if is_list(value) and Enum.all?(value, validator),
        do: {:cont, :ok},
        else: {:halt, {:error, {:invalid_projection_field, field}}}
    end)
  end

  defp valid_decision?(%{"decision" => decision}), do: non_empty_string?(decision)
  defp valid_decision?(_entry), do: false

  defp valid_fact?(%{"fact" => fact, "confidence" => confidence}) do
    non_empty_string?(fact) and valid_confidence?(confidence)
  end

  defp valid_fact?(_entry), do: false

  defp valid_confidence?(confidence) when confidence in @confidence_levels, do: true

  defp valid_confidence?(confidence) when is_number(confidence),
    do: confidence >= 0 and confidence <= 1

  defp valid_confidence?(_confidence), do: false

  defp valid_artifact?(entry) when is_map(entry) do
    Enum.any?(~w(outcome artifact description name), &non_empty_string?(entry[&1]))
  end

  defp valid_artifact?(_entry), do: false

  defp valid_delegated_item?(entry) when is_map(entry) do
    Enum.any?(~w(task objective description result blocker name), &non_empty_string?(entry[&1]))
  end

  defp valid_delegated_item?(_entry), do: false

  defp non_empty_string?(value), do: is_binary(value) and String.trim(value) != ""

  defp validate_delegated_work(attrs) do
    work = Map.fetch!(attrs, "delegated_work")

    valid? =
      is_map(work) and
        MapSet.new(Map.keys(work)) == MapSet.new(@delegated_work_states) and
        Enum.all?(@delegated_work_states, fn state ->
          entries = Map.get(work, state)
          is_list(entries) and Enum.all?(entries, &valid_delegated_item?/1)
        end)

    if valid?,
      do: :ok,
      else: {:error, {:invalid_projection_field, :delegated_work}}
  end

  defp validate_sections(attrs) do
    sections = Map.get(attrs, "sections", [])

    valid? =
      is_list(sections) and Enum.all?(sections, &valid_section?/1) and
        unique_section_names?(sections)

    if valid?,
      do: :ok,
      else: {:error, {:invalid_projection_field, :sections}}
  end

  defp valid_section?(%{"name" => name, "entries" => entries}) when is_list(entries) do
    non_empty_string?(name) and Enum.all?(entries, &valid_section_entry?/1)
  end

  defp valid_section?(_section), do: false

  defp valid_section_entry?(%{"text" => text}), do: non_empty_string?(text)
  defp valid_section_entry?(_entry), do: false

  defp unique_section_names?(sections) do
    names = Enum.map(sections, &(&1["name"] |> String.trim() |> String.downcase()))
    length(names) == length(Enum.uniq(names))
  end

  defp validate_sources(attrs, allowed) do
    sourced = Enum.flat_map(@sourced_fields, &Map.fetch!(attrs, to_string(&1)))

    section_entries =
      attrs |> Map.get("sections", []) |> Enum.flat_map(&Map.fetch!(&1, "entries"))

    delegated =
      attrs
      |> Map.fetch!("delegated_work")
      |> Map.take(@delegated_work_states)
      |> Map.values()
      |> List.flatten()

    Enum.reduce_while(sourced ++ delegated ++ section_entries, :ok, fn entry, :ok ->
      case entry do
        %{"source_event_ids" => ids} when is_list(ids) and ids != [] ->
          if Enum.all?(ids, &(is_binary(&1) and MapSet.member?(allowed, &1))),
            do: {:cont, :ok},
            else: {:halt, {:error, :unknown_projection_source_event}}

        _other ->
          {:halt, {:error, :missing_projection_source_event}}
      end
    end)
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {to_string(key), stringify_keys(value)} end)
  end

  defp stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  defp stringify_keys(value), do: value
end
