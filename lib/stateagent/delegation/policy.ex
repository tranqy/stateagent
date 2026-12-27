defmodule Stateagent.Delegation.Policy do
  @moduledoc """
  Loads the immutable effective policy used by one delegation dispatch.

  Durable global/project/persona preferences are combined with session event
  state and explicit per-call overrides. Persona preferences are soft signals
  only (validated at the `Preference` boundary) and rank between project and
  session. The returned snapshot is the sole policy input to routing and
  includes deterministic provenance for explanation and replay.
  """

  alias Stateagent.Delegation.{Preference, Preferences}
  alias Stateagent.Events
  alias Stateagent.Workspaces.Workspace

  @type snapshot :: %{effective: map(), source: map()}

  @spec load(
          String.t(),
          Workspace.t() | nil,
          String.t(),
          [Preference.t()],
          [term()],
          String.t() | nil
        ) ::
          {:ok, snapshot()} | {:error, term()}
  def load(session_id, workspace, dispatch_id, overrides \\ [], profiles \\ [], persona \\ nil)
      when is_binary(session_id) and is_binary(dispatch_id) and is_list(overrides) and
             is_list(profiles) do
    events = Events.list_session(session_id)

    with {:ok, global} <- Preferences.get(:global),
         {:ok, project} <- project_preference(workspace),
         {:ok, persona} <- persona_preference(persona),
         {:ok, folded} <- Preferences.fold(events, dispatch_id),
         preferences <-
           compact([global, project, persona, folded[:session], folded[:dispatch]] ++ overrides),
         {:ok, effective} <- Preferences.effective(preferences, profiles) do
      {:ok, %{effective: effective, source: source(preferences, events, effective)}}
    end
  end

  defp project_preference(%Workspace{kind: :project, project_id: project_id})
       when not is_nil(project_id),
       do: Preferences.get(:project, to_string(project_id))

  defp project_preference(_workspace), do: {:ok, nil}

  # `persona` is the session's persona snapshot id; a nil id means the session
  # runs without a persona, contributing no persona-scoped signals.
  defp persona_preference(nil), do: {:ok, nil}

  defp persona_preference(persona_id) when is_binary(persona_id),
    do: Preferences.get(:persona, persona_id)

  defp compact(preferences), do: Enum.reject(preferences, &is_nil/1)

  defp source(preferences, events, effective) do
    %{
      "kind" => "effective_delegation_policy",
      "schema_version" => 1,
      "fingerprint" => fingerprint(effective),
      "sources" => Enum.map(preferences, &preference_source(&1, events))
    }
  end

  defp preference_source(%Preference{} = preference, events) do
    %{
      "scope" => Atom.to_string(preference.scope),
      "scope_id" => preference.scope_id || "global",
      "event_id" => preference_event_id(preference, events),
      "fingerprint" => fingerprint(Preference.to_map(preference))
    }
  end

  defp preference_event_id(%Preference{scope: scope} = preference, events)
       when scope in [:session, :dispatch] do
    events
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{type: "delegation.preference", event_id: event_id, payload: %{"preference" => raw}} ->
        with {:ok, restored} <- Preference.new(raw),
             true <- restored == preference,
             do: event_id,
             else: (_ -> nil)

      _event ->
        nil
    end)
  end

  defp preference_event_id(_preference, _events), do: nil

  defp fingerprint(value) do
    value
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end
end
