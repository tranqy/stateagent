defmodule Stateagent.Agent.ContextStrategy do
  @moduledoc """
  Durable context-strategy selection and restoration.

  Strategy is session policy, recorded on the append-only event spine. Legacy
  sessions have the historical `full_conversation` behavior.
  """

  alias Stateagent.Events

  @full :full_conversation
  @summary :summary_working_memory
  @strategies [@full, @summary]
  @default_recent_turn_limit 2

  def default, do: @full
  def default_recent_turn_limit, do: @default_recent_turn_limit
  def options, do: [{"Full conversation", @full}, {"Summary + working memory", @summary}]

  def normalize(nil), do: {:ok, @full}
  def normalize(""), do: {:ok, @full}
  def normalize(strategy) when strategy in @strategies, do: {:ok, strategy}
  def normalize("full_conversation"), do: {:ok, @full}
  def normalize("summary_working_memory"), do: {:ok, @summary}
  def normalize(other), do: {:error, {:invalid_context_strategy, other}}

  def normalize_recent_turn_limit(nil), do: {:ok, @default_recent_turn_limit}

  def normalize_recent_turn_limit(limit) when is_integer(limit) and limit > 0,
    do: {:ok, limit}

  def normalize_recent_turn_limit(limit),
    do: {:error, {:invalid_context_recent_turns, limit}}

  def select(session_id, runner_id, requested, opts \\ []) do
    with {:ok, strategy} <- normalize(requested),
         :ok <- supported(strategy, runner_id) do
      if strategy == @summary do
        payload = %{
          "strategy" => to_string(strategy),
          "runner_id" => runner_id,
          "restored" => Keyword.get(opts, :restored, false)
        }

        case Events.emit(
               session_id,
               "context.strategy.selected",
               payload,
               event_opts(runner_id, opts)
             ) do
          {:ok, _event} -> {:ok, strategy}
          {:error, _changeset} = error -> error
        end
      else
        {:ok, strategy}
      end
    else
      {:error, reason} = error ->
        Events.emit(
          session_id,
          "context.strategy.rejected",
          %{
            "strategy" => strategy_payload(requested),
            "runner_id" => runner_id,
            "reason" => inspect(reason)
          },
          event_opts(runner_id, opts)
        )

        error
    end
  end

  def load(events) do
    events
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{type: "context.strategy.selected", payload: %{"strategy" => strategy}} ->
        case normalize(strategy) do
          {:ok, value} -> value
          {:error, _reason} -> nil
        end

      %{type: "session.started", payload: %{"context_strategy" => strategy}} ->
        case normalize(strategy) do
          {:ok, value} -> value
          {:error, _reason} -> nil
        end

      _event ->
        nil
    end)
    |> then(&(&1 || @full))
  end

  def load_recent_turn_limit(events) do
    events
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{
        type: "session.started",
        payload: %{"context_recent_turns" => recent_turn_limit}
      } ->
        case normalize_recent_turn_limit(recent_turn_limit) do
          {:ok, value} -> value
          {:error, _reason} -> nil
        end

      _event ->
        nil
    end)
    |> then(&(&1 || @default_recent_turn_limit))
  end

  def supported(@full, _runner_id), do: :ok
  def supported(@summary, "native"), do: :ok

  def supported(@summary, runner_id),
    do: {:error, {:context_strategy_unsupported, @summary, runner_id}}

  defp strategy_payload(nil), do: nil

  defp strategy_payload(strategy) when is_binary(strategy) or is_atom(strategy),
    do: to_string(strategy)

  defp strategy_payload(strategy), do: inspect(strategy)

  defp event_opts(runner_id, opts) do
    [
      causation_id: Keyword.get(opts, :causation_id),
      correlation_id: Keyword.get(opts, :correlation_id),
      provenance:
        Events.provenance(:harness, "context_strategy",
          initiated_by: Events.actor(:user, "operator"),
          runner: Events.actor(:runner, runner_id)
        )
    ]
  end
end
