defmodule Stateagent.Test.DelegationStubRunner do
  @moduledoc false

  @behaviour Stateagent.Runner

  alias Stateagent.Events
  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Capabilities.{Model, PermissionMode, Source}

  @models ~w(claude/stub codex/stub opencode/stub)

  @impl true
  def capabilities(_opts) do
    {:ok, source} = Source.new(kind: :configured, version: "delegation-stub")

    models =
      Enum.map(@models, fn id ->
        {:ok, model} = Model.new(id: id, label: id, provider_value: {:stub, id})
        model
      end)

    {:ok, permission_mode} =
      PermissionMode.new(
        id: "stub/guarded",
        label: "Guarded",
        description: "Stubbed permission boundary",
        provider_value: :guarded,
        filesystem: :workspace_write,
        commands: :prompt,
        network: :prompt
      )

    Capabilities.new(
      runner_id: inspect(__MODULE__),
      provider_id: "delegation-stub",
      availability: :available,
      source: source,
      models: models,
      permission_modes: [permission_mode],
      metadata: %{
        provider_defaults: %{permission_mode_id: permission_mode.id},
        nil_selection_compatibility: %{permission_mode: :provider_owned}
      }
    )
  end

  @impl true
  def first_turn(prompt, opts) do
    test_pid = Keyword.fetch!(opts, :test_pid)
    workspace = Keyword.fetch!(opts, :workspace)
    send(test_pid, {:delegation_stub_prompt, prompt})
    prompt = objective(prompt)
    send(test_pid, {:delegation_stub_started, self(), prompt, workspace})

    send(
      test_pid,
      {:delegation_stub_permission_mode,
       get_in(opts, [
         :selections,
         Access.key(:permission_mode),
         Access.key(:effective),
         Access.key(:id)
       ])}
    )

    send(
      test_pid,
      {:delegation_stub_capabilities,
       Enum.map(Keyword.get(opts, :delegation_profiles, []), & &1.identity.id),
       Keyword.get(opts, :delegation_models, %{})}
    )

    if String.starts_with?(prompt, "hold:") do
      receive do
        :continue -> :ok
      end
    end

    if String.starts_with?(prompt, "recover:") do
      emit(opts, "error", %{"stage" => "tool.call", "reason" => "unknown_tool"})
      emit(opts, "error", %{"stage" => "adapter", "reason" => "followed_by_completion"})
      send(test_pid, {:delegation_stub_errored, self()})

      receive do
        :continue -> :ok
      end
    end

    if String.starts_with?(prompt, "fail:") or String.starts_with?(prompt, "hold:fail:") do
      emit(opts, "error", %{"reason" => "stub_failure", "stage" => "adapter"})
      {:error, :stub_failure}
    else
      final_text = "stub result: " <> prompt

      emit(opts, "turn.completed", %{
        "final_text" => final_text,
        "stop_reason" => "end_turn",
        "turn" => 1
      })

      {:ok,
       %{
         session_id: Keyword.fetch!(opts, :session_id),
         runner_state: %{prompt: prompt},
         final_text: final_text,
         stop_reason: "end_turn",
         turn: 1
       }}
    end
  end

  @impl true
  def continue_turn(state, message, opts) do
    send(Keyword.fetch!(opts, :test_pid), {:delegation_stub_continued, state, message})
    first_turn("continued:" <> message, opts)
  end

  @impl true
  def recoverable?(_reason), do: false

  # Tests script the stub through the objective; the full prompt is reported
  # separately.
  defp objective(prompt) do
    case Regex.run(~r/\A## Objective\n\n(.*?)(?:\n\n## |\z)/s, prompt) do
      [_all, objective] -> objective
      nil -> prompt
    end
  end

  defp emit(opts, type, payload) do
    Events.emit(
      Keyword.fetch!(opts, :session_id),
      type,
      payload,
      provenance:
        Events.provenance(:runner, "delegation-stub",
          initiated_by: Events.actor(:agent, "delegate"),
          runner: Events.actor(:runner, "delegation-stub")
        ),
      causation_id: Keyword.fetch!(opts, :causation_id),
      correlation_id: Keyword.fetch!(opts, :correlation_id)
    )
  end
end
