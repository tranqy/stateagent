defmodule Stateagent.SelectionsTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Events
  alias Stateagent.Events.Event
  alias Stateagent.Runner.Capabilities.Source
  alias Stateagent.Runner.RequestedSelections
  alias Stateagent.Runner.SelectionError
  alias Stateagent.Runner.SelectionPolicy
  alias Stateagent.Selections

  @snapshot %{
    "schema_version" => 2,
    "runner_id" => "native",
    "semantic_fingerprint" => %{
      "algorithm" => "sha256",
      "revision" => 1,
      "value" => String.duplicate("a", 64)
    },
    "requested" => %{"model_id" => "model/a", "permission_mode_id" => nil},
    "effective" => %{
      "model" => %{"id" => "model/a", "source" => "session_override"},
      "permission_mode" => %{"id" => "guarded", "source" => "runner_default"}
    }
  }

  test "fold restores the first completed resolution and ignores later rejected attempts" do
    events = [
      event("selection.requested", %{}),
      event("selection.resolved", %{"selections" => @snapshot}),
      event("selection.requested", %{}),
      event("selection.rejected", %{"status" => "rejected"})
    ]

    assert Selections.fold(events) == {:ok, @snapshot}
  end

  test "fold retains session.started compatibility for historical logs" do
    assert Selections.fold([event("session.started", %{"selections" => @snapshot})]) ==
             {:ok, @snapshot}
  end

  test "fold reports legacy when neither event family contains a snapshot" do
    assert Selections.fold([event("error", %{})]) == :legacy
  end

  test "preview rejects an unknown runner id before resolving" do
    assert Selections.preview("not-a-runner", %{}, []) == {:error, :unknown_runner}
  end

  test "preview validates requested params before resolving" do
    assert {:error, {:invalid_selection, :model_id, "  "}} =
             Selections.preview("native", %{"model_id" => "  "}, [])
  end

  test "rejected events recursively redact secret-bearing fields inside structs" do
    session_id = "sess-struct-redaction-#{Ecto.UUID.generate()}"
    context = selection_context(session_id)

    error = %SelectionError{
      code: :invalid_selection,
      message: "invalid selection",
      kind: :model,
      runner_id: "native",
      details: %{
        source: %Source{kind: :discovered, raw: %{api_key: "do-not-persist"}}
      }
    }

    assert {:ok, rejected} = Selections.rejected(context, error)
    assert rejected.payload["error"]["details"]["source"]["raw"]["api_key"] == "[REDACTED]"
    refute inspect(rejected.payload) =~ "do-not-persist"
  end

  test "confirmation records an unexpected verification error without raising" do
    session_id = "sess-confirmation-error-#{Ecto.UUID.generate()}"
    context = selection_context(session_id)

    policy = %SelectionPolicy{
      runner: Stateagent.Runner.Native,
      runner_id: "native",
      requested: %RequestedSelections{},
      permission_mode: nil
    }

    assert {:ok, confirmation} =
             Selections.confirmation(context, policy, nil, {:error, :unexpected})

    assert confirmation.payload["required"] == false
    assert confirmation.payload["status"] == "rejected"
  end

  defp selection_context(session_id) do
    {:ok, requested} =
      Events.emit(session_id, "selection.requested", %{"schema_version" => 1})

    %{
      session_id: session_id,
      correlation_id: Ecto.UUID.generate(),
      causation_id: requested.event_id
    }
  end

  defp event(type, payload), do: %Event{type: type, payload: payload, session_id: "sess-fold"}
end
