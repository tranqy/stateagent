defmodule Stateagent.Test.OpaqueRunner do
  @moduledoc false

  @behaviour Stateagent.Runner

  @impl true
  def capabilities(_opts) do
    {:ok, source} =
      Stateagent.Runner.Capabilities.Source.new(
        kind: :configured,
        version: "opaque-provider-owned-v1"
      )

    Stateagent.Runner.Capabilities.new(
      runner_id: "opaque",
      availability: :available,
      source: source,
      metadata: %{
        nil_selection_compatibility: %{
          model: :provider_owned,
          permission_mode: :provider_owned
        }
      }
    )
  end

  @impl true
  def first_turn(prompt, opts) do
    test_pid = Keyword.fetch!(opts, :test_pid)
    state = {:opaque, make_ref(), [prompt]}
    send(test_pid, {:opaque_first_turn, prompt, state})
    send(test_pid, {:opaque_workspace, Keyword.fetch!(opts, :workspace)})
    controlled_result(opts, state, 1)
  end

  @impl true
  def continue_turn(state, user_message, opts) do
    test_pid = Keyword.fetch!(opts, :test_pid)
    send(test_pid, {:opaque_continuation, state, user_message})
    send(test_pid, {:opaque_workspace, Keyword.fetch!(opts, :workspace)})

    case user_message do
      "recover" ->
        {:error, :runner_says_retry, {:recovered, state, user_message}}

      "fatal" ->
        {:error, :runner_says_stop, state}

      _other ->
        controlled_result(
          opts,
          {:continued, state, user_message},
          Keyword.fetch!(opts, :turn)
        )
    end
  end

  @impl true
  def recoverable?(:runner_says_retry), do: true
  def recoverable?(_reason), do: false

  defp controlled_result(opts, state, turn) do
    if opts[:await_idle_control] do
      test_pid = Keyword.fetch!(opts, :test_pid)
      send(test_pid, {:opaque_turn_ready, self(), state})

      receive do
        {:finish_turn, :success} ->
          result(opts, state, turn)

        {:finish_turn, {:recoverable, returned_state}} ->
          {:error, :runner_says_retry, returned_state}

        {:finish_turn, {:error, reason}} ->
          {:error, reason}

        {:finish_turn, :crash} ->
          exit(:opaque_runner_crash)
      end
    else
      result(opts, state, turn)
    end
  end

  defp result(opts, state, turn) do
    {:ok,
     %{
       session_id: Keyword.fetch!(opts, :session_id),
       runner_state: state,
       final_text: "fake",
       stop_reason: "stop",
       turn: turn
     }}
  end
end
