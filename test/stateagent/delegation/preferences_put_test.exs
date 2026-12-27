defmodule Stateagent.Delegation.PreferencesPutTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Delegation.{Preference, PreferenceRecord, Preferences}
  alias Stateagent.Repo

  # Regression: `put/1` used to pin-match the input against its own
  # serialized round-trip and silently skip persistence when they differed
  # only in nested-map key shape (e.g. atom-keyed priorities), returning
  # {:ok, _} without writing a row. The normalized preference is what must
  # be persisted.
  test "persists a preference built with atom-keyed priorities" do
    {:ok, preference} =
      Preference.new(%{
        scope: :persona,
        scope_id: "7",
        routing_mode: :ask_first,
        preferred: %{"codex" => []},
        priorities: %{cost: "low", speed: "normal", quality: "high"}
      })

    assert {:ok, saved} = Preferences.put(preference)
    assert saved.scope == :persona
    assert saved.preferred == %{"codex" => []}
    assert saved.priorities == %{"cost" => "low", "speed" => "normal", "quality" => "high"}

    assert [%PreferenceRecord{scope: "persona", scope_id: "7"}] = Repo.all(PreferenceRecord)

    assert {:ok, ^saved} = Preferences.get(:persona, "7")
  end
end
