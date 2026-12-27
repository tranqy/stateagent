defmodule Stateagent.Runner.Persona do
  @moduledoc """
  Persona-snapshot injection resolution for the four runners. The
  mechanisms are compared in `docs/persona-prompt-injection.md`.

  The session-start snapshot (`Stateagent.Agent.SessionStart`, carried in the
  loop config beside the delegation keys) is resolved ONCE here into the
  runner-agnostic injection decision; each provider maps that decision onto
  its own documented mechanism:

  | runner   | `:layer` (append after the runner default)         | `:replace` (replace the runner default)            |
  |----------|----------------------------------------------------|----------------------------------------------------|
  | native   | `SystemPrompt.resolve/2` composition               | same slot                                          |
  | claude   | `--append-system-prompt <text>`                    | `--system-prompt <text>`                           |
  | codex    | `-c developer_instructions=<text>`                 | `-c model_instructions_file=<path>` (file-mediated; degrades to `:layer` when staging fails) |
  | opencode | `system` body field on `POST /session/:id/message` | **degrades to `:layer`** — OpenCode assembles the agent prompt + context ahead of the field server-side, so a per-session replace is impossible |

  A per-call `:system` override outranks the persona in every runner: a
  binary is used verbatim and `false` disables the system message outright —
  either way the persona does not ride that call.

  Whatever was injected is always visible verbatim in the session's raw
  `llm.request` / `runner.raw` payloads — no separate event.
  """

  @type injection :: %{mode: :layer | :replace, prompt: String.t()}

  @doc """
  Resolves the persona injection for a runner call from its options.

  Returns `%{mode: :layer | :replace, prompt: text}` or `nil` (no persona, a
  per-call `:system` override, or a snapshot without full text — session
  start already fails closed on unresolvable personas, so this side fails
  open to the runner default).
  """
  @spec injection(keyword()) :: injection() | nil
  def injection(opts) when is_list(opts) do
    if override?(opts) do
      nil
    else
      snapshot_injection(Keyword.get(opts, :persona_snapshot))
    end
  end

  # A per-call override is any explicit `:system` opt: a binary (used
  # verbatim) or `false` (no system message). An explicit nil is "absent".
  defp override?(opts) do
    case Keyword.get(opts, :system) do
      nil -> false
      false -> true
      system when is_binary(system) -> true
      _other -> false
    end
  end

  # Snapshots come from SessionStart (which guarantees full text), but the
  # loop options are open: anything short of a full-text prompt injects
  # nothing rather than an empty layer.
  defp snapshot_injection(%{"prompt" => prompt, "composition" => "layer"})
       when is_binary(prompt),
       do: full_text_injection(:layer, prompt)

  defp snapshot_injection(%{"prompt" => prompt, "composition" => "replace"})
       when is_binary(prompt),
       do: full_text_injection(:replace, prompt)

  defp snapshot_injection(_snapshot), do: nil

  # The FULL-TEXT invariant (SessionStart.restore_persona/1): a blank prompt
  # is an id-only reference in disguise and never injects.
  defp full_text_injection(mode, prompt) do
    if String.trim(prompt) == "", do: nil, else: %{mode: mode, prompt: prompt}
  end
end
