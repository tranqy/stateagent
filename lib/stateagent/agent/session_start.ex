defmodule Stateagent.Agent.SessionStart do
  @moduledoc """
  Session-start resolution for the persona and orchestration-pattern knobs.

  Both knobs resolve once, at session start — project default first, explicit
  session choice wins — and the resolved values are recorded verbatim in the
  `session.started` payload for replay. The persona is snapshotted FULL TEXT:
  a session never references a live persona row mid-flight (id-only
  references are forbidden by invariant), which is what makes persona edits
  and hard deletes replay-safe.

  The resolved values also ride the session opts into the loop config
  (`Stateagent.Agent.Loop` carries `:orchestration_pattern` and
  `:persona_snapshot` beside the delegation config), where pattern-dependent
  prompt composition and budget defaults consume them.
  """

  alias Stateagent.Personas
  alias Stateagent.Personas.Persona
  alias Stateagent.Projects.Project

  @orchestration_patterns [:autonomous_delegator, :prompt_feeder, :serial_pipeline]
  @default_pattern :autonomous_delegator
  @snapshot_schema_version 1
  @snapshot_keys 8

  # Runners whose tools this harness dispatches itself. The external CLIs run
  # their own tools, so a persona's allowlist cannot bind them.
  @tool_allowlist_runner_ids ["native"]

  @type orchestration_pattern :: :autonomous_delegator | :prompt_feeder | :serial_pipeline

  # String-keyed so the snapshot is already in `session.started` payload
  # shape: what is resolved is exactly what the spine records, byte for byte.
  @type persona_snapshot :: %{
          optional(String.t()) => term()
        }

  @type resolution :: %{
          orchestration_pattern: orchestration_pattern(),
          persona: persona_snapshot() | nil
        }

  @doc "The valid orchestration-pattern values."
  @spec orchestration_patterns() :: [orchestration_pattern(), ...]
  def orchestration_patterns, do: @orchestration_patterns

  @doc "The orchestration pattern used when neither the session nor the project chose one."
  @spec default_orchestration_pattern() :: orchestration_pattern()
  def default_orchestration_pattern, do: @default_pattern

  @doc """
  Resolves the session-start persona and orchestration pattern.

  `opts` may carry the explicit session choices: `:orchestration_pattern`
  (atom or string form of `orchestration_patterns/0`) and either a
  `:persona_id` referencing a durable persona or a pre-resolved
  `:persona_snapshot` (e.g. restored from a parent's reservation — validated
  with `restore_persona/1`). `project` is the session's project when the
  session targets one; its defaults are read from the project record and
  lose to explicit session choices.

  An explicit persona id that no longer resolves fails closed with
  `{:error, {:persona_not_found, id}}` — never a silently persona-less
  session; an unrecognized pattern fails with
  `{:error, {:invalid_orchestration_pattern, value}}`.
  """
  @spec resolve(keyword(), Project.t() | nil) :: {:ok, resolution()} | {:error, term()}
  def resolve(opts, project \\ nil) when is_list(opts) do
    with {:ok, pattern} <- resolve_pattern(opts, project),
         {:ok, persona} <- resolve_persona(opts, project) do
      {:ok, %{orchestration_pattern: pattern, persona: persona}}
    end
  end

  # Persona ids are the durable table's integer PKs; forms and JSON may
  # carry them as strings.
  defguardp persona_id?(id) when is_integer(id) or (is_binary(id) and id != "")

  @doc """
  Restores a persona snapshot recorded in a `session.started` payload
  (session resume; delegated-child restore).

  Fails closed with `:invalid_persona_snapshot` unless the snapshot carries
  the full persona text — an id-only reference or a blank prompt rejects,
  because a session must never depend on the live persona row.
  """
  @spec restore_persona(term()) ::
          {:ok, persona_snapshot()} | {:error, :invalid_persona_snapshot}
  def restore_persona(
        %{"schema_version" => @snapshot_schema_version, "id" => id, "name" => name} = snapshot
      )
      when is_binary(name) and name != "" and persona_id?(id) do
    if full_text?(snapshot) and valid_shape?(snapshot) do
      {:ok, snapshot}
    else
      {:error, :invalid_persona_snapshot}
    end
  end

  def restore_persona(_snapshot), do: {:error, :invalid_persona_snapshot}

  @doc """
  Checks that `runner_id` can enforce the persona's tool allowlist.

  An empty allowlist sets no limit, so every runner supports it. Otherwise a
  runner that cannot enforce the list fails with
  `{:error, {:tool_allowlist_unsupported, runner_id}}` instead of running
  without the limit the persona shows.
  """
  @spec check_tool_allowlist(persona_snapshot() | nil, String.t()) ::
          :ok | {:error, {:tool_allowlist_unsupported, String.t()}}
  def check_tool_allowlist(%{"tool_allowlist" => [_ | _]}, runner_id)
      when runner_id not in @tool_allowlist_runner_ids,
      do: {:error, {:tool_allowlist_unsupported, runner_id}}

  def check_tool_allowlist(_persona, _runner_id), do: :ok

  @doc "The permission mode the persona sets as its session default, or `nil`."
  @spec permission_mode_id(persona_snapshot() | nil) :: String.t() | nil
  def permission_mode_id(nil), do: nil
  def permission_mode_id(persona), do: persona["permission_mode_id"]

  # The FULL-TEXT invariant: a snapshot without the complete persona prompt
  # is an id-only reference in disguise and never restores.
  defp full_text?(%{"prompt" => prompt}) when is_binary(prompt), do: String.trim(prompt) != ""
  defp full_text?(_snapshot), do: false

  defp valid_shape?(%{"composition" => composition, "tool_allowlist" => allowlist} = snapshot)
       when composition in ["layer", "replace"] and is_list(allowlist) and
              is_map(snapshot) and map_size(snapshot) == @snapshot_keys do
    strings_or_nil?(snapshot["description"]) and strings_or_nil?(snapshot["permission_mode_id"]) and
      Enum.all?(allowlist, &is_binary/1)
  end

  defp valid_shape?(_snapshot), do: false

  defp strings_or_nil?(value), do: is_binary(value) or is_nil(value)

  defp resolve_pattern(opts, project) do
    explicit = Keyword.get(opts, :orchestration_pattern)
    project_default = project && Map.get(project, :orchestration_pattern)

    case validate_orchestration_pattern(explicit || project_default || @default_pattern) do
      {:ok, pattern} -> {:ok, pattern}
      {:error, _} -> {:error, {:invalid_orchestration_pattern, explicit || project_default}}
    end
  end

  @doc """
  Canonicalizes an orchestration-pattern choice given in atom or string form.

  Returns `{:ok, pattern}` from `orchestration_patterns/0`, or
  `{:error, {:invalid_orchestration_pattern, value}}` for anything else.
  """
  @spec validate_orchestration_pattern(term()) ::
          {:ok, orchestration_pattern()} | {:error, {:invalid_orchestration_pattern, term()}}
  def validate_orchestration_pattern(value) when value in @orchestration_patterns,
    do: {:ok, value}

  # Event payloads and forms carry the string form; canonicalize without
  # creating atoms (the string form is compared, never `String.to_atom`d).
  def validate_orchestration_pattern(value) when is_binary(value) do
    case Enum.find(@orchestration_patterns, &(Atom.to_string(&1) == value)) do
      nil -> {:error, {:invalid_orchestration_pattern, value}}
      pattern -> {:ok, pattern}
    end
  end

  def validate_orchestration_pattern(value),
    do: {:error, {:invalid_orchestration_pattern, value}}

  defp resolve_persona(opts, project) do
    project_default_id = project && Map.get(project, :default_persona_id)

    cond do
      snapshot = Keyword.get(opts, :persona_snapshot) -> restore_persona(snapshot)
      id = Keyword.get(opts, :persona_id) -> snapshot_persona(id)
      id = project_default_id -> snapshot_persona(id)
      true -> {:ok, nil}
    end
  end

  defp snapshot_persona(id) do
    case fetch_persona(id) do
      %Persona{} = persona ->
        {:ok, snapshot(persona)}

      nil ->
        {:error, {:persona_not_found, id}}
    end
  end

  # Integer ids are the durable PKs; string ids come from forms and JSON
  # payloads (canonicalized back, never turned into atoms). Any other shape
  # simply does not resolve — the start then fails closed.
  defp fetch_persona(id) when is_integer(id), do: Personas.get_persona(id)

  defp fetch_persona(id) when is_binary(id) do
    case Integer.parse(String.trim(id)) do
      {integer, ""} -> Personas.get_persona(integer)
      _ -> nil
    end
  end

  defp fetch_persona(_id), do: nil

  # Snapshot records the persona's full v1 field set: the
  # prompt verbatim, composition, and the constraint fields a session needs
  # to re-derive behavior without reading the (mutable, deletable) row.
  defp snapshot(%Persona{} = persona) do
    %{
      "schema_version" => @snapshot_schema_version,
      "id" => persona.id,
      "name" => persona.name,
      "description" => persona.description,
      "prompt" => persona.prompt,
      "composition" => Atom.to_string(persona.composition),
      "tool_allowlist" => persona.tool_allowlist || [],
      "permission_mode_id" => persona.permission_mode_id
    }
  end
end
