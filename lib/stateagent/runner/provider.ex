defmodule Stateagent.Runner.Provider do
  @moduledoc """
  Translation boundary between a stable runner lifecycle and a volatile
  external-provider wire protocol.

  Provider modules conservatively normalize messages they understand and fold
  provider-specific continuation/result state. Transport and raw capture stay
  in the adapter, so this contract works for Port, HTTP, and future transports
  without losing unknown wire messages.
  """

  @type normalized_event :: {String.t(), map()}
  @type outcome ::
          {:ok, term(), String.t(), term()}
          | {:error, term(), term() | nil}

  @callback initial_state(term() | nil) :: term()
  @callback consume(map(), term()) :: {term(), [normalized_event()]}
  @callback outcome(non_neg_integer(), term()) :: outcome()
end
