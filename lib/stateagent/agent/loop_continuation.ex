defmodule Stateagent.Agent.LoopContinuation do
  @moduledoc false

  @enforce_keys [:messages, :turn, :next_round, :usage, :max_turns, :recorded]
  defstruct [:messages, :turn, :next_round, :usage, :max_turns, :recorded, :round_boundary_acc]

  @type t :: %__MODULE__{
          messages: [map()],
          turn: pos_integer(),
          next_round: pos_integer(),
          usage: %{input: non_neg_integer(), output: non_neg_integer()},
          max_turns: pos_integer(),
          # Count of messages already recorded in persisted llm.request
          # payloads: follow-up rounds record only
          # the delta past this prefix.
          recorded: non_neg_integer(),
          # The `:round_boundary` hook's accumulator at the pause, so an
          # extended turn keeps its mid-turn integration state.
          round_boundary_acc: term()
        }
end
