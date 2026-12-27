defmodule Stateagent.Tools.Checkpoint do
  @moduledoc """
  The agent's checkpoint tool: the model calls it when it finishes a sub-task
  inside a long turn.

  The tool itself does nothing but acknowledge. The request is read off the
  message list at the next round boundary by
  `Stateagent.Runner.Native.MidTurnIntegration`, which integrates the turn so
  far into the context projection with trigger `checkpoint` (rate-limited per
  turn). Sessions that do not integrate mid-turn (`full_conversation`) ignore
  it, so calling it is always safe.
  """

  @behaviour Stateagent.Tool

  @max_note_bytes 500

  @impl true
  def name, do: "checkpoint"

  @impl true
  def description do
    "Call this alone, right after you finish a sub-task in a long turn. Your work so far " <>
      "is then summarized into your working memory before your next request, keeping the " <>
      "context small; session_history recovers any detail later. Limited per turn."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "completed" => %{
          "type" => "string",
          "description" => "One line: the sub-task you just finished"
        }
      }
    }
  end

  @impl true
  def requires_approval?, do: false

  @impl true
  def run(input, _context) when is_map(input) do
    case note(input) do
      nil -> {:ok, "Checkpoint noted."}
      note -> {:ok, "Checkpoint noted: " <> note}
    end
  end

  def run(_input, _context), do: {:ok, "Checkpoint noted."}

  @doc """
  The checkpoint's `completed` note from a tool-call input, trimmed and capped
  at #{@max_note_bytes} bytes, or `nil`.
  """
  @spec note(map()) :: String.t() | nil
  def note(%{"completed" => completed}) when is_binary(completed) do
    case String.trim(completed) do
      "" -> nil
      note -> truncate(note)
    end
  end

  def note(_input), do: nil

  defp truncate(note) when byte_size(note) <= @max_note_bytes, do: note

  defp truncate(note) do
    note
    |> binary_part(0, @max_note_bytes)
    |> String.chunk(:valid)
    |> List.first()
    |> Kernel.<>("…")
  end
end
