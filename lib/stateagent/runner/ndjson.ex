defmodule Stateagent.Runner.NDJSON do
  @moduledoc """
  Lossless line decoder for external harness streams.

  The caller retains the original line for event capture; decoding only
  supplies the parsed representation used to normalize known messages.
  """

  @type decoded ::
          {:json, map(), raw :: binary()}
          | {:invalid, Jason.DecodeError.t(), raw :: binary()}
          | {:blank, raw :: binary()}

  @spec decode_line(binary()) :: decoded()
  def decode_line(raw) when is_binary(raw) do
    case String.trim(raw) do
      "" ->
        {:blank, raw}

      json ->
        case Jason.decode(json) do
          {:ok, value} when is_map(value) ->
            {:json, value, raw}

          {:ok, _value} ->
            {:invalid, %Jason.DecodeError{position: 0, token: nil, data: json}, raw}

          {:error, error} ->
            {:invalid, error, raw}
        end
    end
  end
end
