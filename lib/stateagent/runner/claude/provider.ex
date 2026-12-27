defmodule Stateagent.Runner.Claude.Provider do
  @moduledoc false

  @behaviour Stateagent.Runner.Provider

  alias Stateagent.Agent.OrchestrationMode
  alias Stateagent.Runner.Persona
  alias Stateagent.Runner.SelectionBinding

  @impl true
  def initial_state(handle), do: %{handle: handle, terminal: nil, error_code: nil}

  @doc false
  def command(prompt, opts), do: command_spec(prompt, nil, opts)

  @doc false
  def continue_command(handle, prompt, opts), do: command_spec(prompt, handle, opts)

  @doc false
  def bind_selections(opts) do
    SelectionBinding.bind(opts, "claude", %{
      validate_model: &SelectionBinding.validate_binary(:model, "claude", &1),
      validate_permission: &SelectionBinding.validate_binary(:permission_mode, "claude", &1),
      reject_conflicts: fn opts, model, permission ->
        with :ok <- SelectionBinding.reject_conflict(opts, "claude", :model, model),
             :ok <- SelectionBinding.reject_conflict(opts, "claude", :permission_mode, permission) do
          :ok
        end
      end,
      reject_raw_arguments: fn opts ->
        SelectionBinding.reject_raw_arguments(Keyword.get(opts, :claude_args, []), "claude")
      end,
      finish: fn opts, model, permission, _derived ->
        {:ok,
         opts
         |> Keyword.put(:model, model)
         |> Keyword.put(:permission_mode, permission)}
      end
    })
  end

  @impl true
  def consume(message, state) do
    state = remember_error(message, state)

    state =
      case terminal(message, state) do
        :continue -> state
        terminal -> %{state | terminal: terminal}
      end

    {state, normalize(message)}
  end

  @impl true
  def outcome(status, %{terminal: {:ok, result}}) when status == 0 do
    {:ok, result.handle, result.final_text, result.stop_reason}
  end

  def outcome(_status, %{terminal: {:error, reason, handle}}), do: {:error, reason, handle}

  def outcome(status, %{terminal: {:ok, _result}, handle: handle}),
    do: {:error, {:exit_status, status}, handle}

  def outcome(status, %{terminal: nil, handle: handle}),
    do: {:error, {:missing_result, status}, handle}

  defp normalize(%{"type" => "assistant", "message" => message}) do
    content = Map.get(message, "content", [])
    text = content |> Enum.filter(&match?(%{"type" => "text"}, &1)) |> Enum.map_join(& &1["text"])

    response =
      if text == "" do
        []
      else
        [
          {"llm.response",
           %{
             "raw" => %{
               "choices" => [%{"message" => %{"role" => "assistant", "content" => text}}],
               "usage" => Map.get(message, "usage", %{})
             }
           }}
        ]
      end

    response ++
      for %{"type" => "tool_use", "id" => id, "name" => name} = block <- content do
        {"tool.call",
         %{"id" => id, "tool_use_id" => id, "name" => name, "input" => block["input"] || %{}}}
      end
  end

  defp normalize(%{"type" => "user", "message" => %{"content" => content}})
       when is_list(content) do
    for %{"type" => "tool_result", "tool_use_id" => id} = block <- content do
      {"tool.result",
       %{
         "tool_use_id" => id,
         "content" => normalize_content(block["content"]),
         "is_error" => block["is_error"] || false
       }}
    end
  end

  defp normalize(_message), do: []

  defp terminal(%{"type" => "result", "subtype" => "error_max_turns"} = result, _state) do
    {:error, :max_turns_exceeded, result["session_id"]}
  end

  defp terminal(%{"type" => "result", "is_error" => true} = result, state) do
    {:error, terminal_error(result, state), result["session_id"]}
  end

  defp terminal(%{"type" => "result", "subtype" => "success"} = result, _state) do
    {:ok,
     %{
       handle: result["session_id"],
       final_text: result["result"] || "",
       stop_reason: "stop"
     }}
  end

  defp terminal(%{"type" => "result"} = result, state) do
    {:error, terminal_error(result, state), result["session_id"]}
  end

  defp terminal(_message, _state), do: :continue

  defp remember_error(%{"type" => "assistant", "error" => code}, state)
       when is_binary(code) and code != "",
       do: %{state | error_code: code}

  defp remember_error(_message, state), do: state

  defp terminal_error(result, state) do
    status = present(result["terminal_reason"]) || present(result["subtype"]) || "unknown"
    code = present(result["error"]) || state.error_code || status

    {:claude_error,
     %{
       code: code,
       status: status,
       message: public_error_message(code, status, result["result"])
     }}
  end

  defp public_error_message("authentication_failed", _status, result) do
    if is_binary(result) and String.contains?(String.downcase(result), "oauth session expired") do
      "Failed to authenticate: OAuth session expired and could not be refreshed"
    else
      "Claude authentication failed; repair the Claude login interactively"
    end
  end

  defp public_error_message(code, status, _result),
    do: "Claude reported #{code} (#{status})"

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp present(_value), do: nil

  defp command_spec(prompt, resume, opts) do
    workspace_path = Keyword.fetch!(opts, :workspace).path
    args = ["-p", prompt, "--output-format", "stream-json", "--verbose"]
    args = if resume, do: args ++ ["--resume", resume], else: args
    args = maybe_arg(args, "--model", Keyword.get(opts, :model))
    args = maybe_arg(args, "--permission-mode", Keyword.get(opts, :permission_mode))
    args = maybe_arg(args, "--max-turns", Keyword.get(opts, :max_turns))
    injection = OrchestrationMode.runner_injection(opts, Persona.injection(opts))
    args = maybe_system_arg(args, Keyword.get(opts, :system), injection)
    args = args ++ Keyword.get(opts, :claude_args, [])

    %{
      executable: Keyword.get(opts, :claude_executable, "claude"),
      args: Enum.map(args, &to_string/1),
      session_id: Keyword.fetch!(opts, :session_id),
      # `-p` mode is non-interactive: leaving stdin open parks the CLI on a
      # read forever when it was not handed a tty (see PortCommand).
      stdin: :null,
      turn_deadline_ms: Keyword.get(opts, :turn_deadline_ms),
      cd: workspace_path
    }
    |> maybe_put(:env, Keyword.get(opts, :env))
  end

  defp maybe_arg(args, _flag, nil), do: args
  defp maybe_arg(args, flag, value), do: args ++ [flag, value]

  # Persona and orchestration-mode injection: the per-call
  # system override outranks both; `:replace` takes the resolved slot, and
  # `:layer` appends after the runner default.
  defp maybe_system_arg(args, system, _persona) when is_binary(system),
    do: args ++ ["--system-prompt", system]

  defp maybe_system_arg(args, false, _persona), do: args ++ ["--system-prompt", ""]

  defp maybe_system_arg(args, _system, %{mode: :replace, prompt: prompt}),
    do: args ++ ["--system-prompt", prompt]

  defp maybe_system_arg(args, _system, %{mode: :layer, prompt: prompt}),
    do: args ++ ["--append-system-prompt", prompt]

  defp maybe_system_arg(args, _system, nil), do: args

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp normalize_content(content) when is_binary(content), do: content
  defp normalize_content(content) when is_list(content), do: Jason.encode!(content)
  defp normalize_content(nil), do: ""
  defp normalize_content(content), do: inspect(content)
end
