defmodule Stateagent.Runner.Codex.Provider do
  @moduledoc """
  Volatile Codex CLI protocol mapping kept behind the stable runner contract.

  This module owns command-line shape and interpretation of documented JSONL
  records. Unknown records remain observable as `runner.raw` events but do not
  acquire guessed Stateagent semantics.
  """

  @behaviour Stateagent.Runner.Provider

  alias Stateagent.Agent.OrchestrationMode
  alias Stateagent.Runner.Persona
  alias Stateagent.Runner.SelectionBinding

  @doc false
  def bind_selections(opts) do
    SelectionBinding.bind(opts, "codex", %{
      validate_model: &SelectionBinding.validate_binary(:model, "codex", &1),
      validate_permission: &permission_arguments/1,
      reject_conflicts: fn opts, model, permission ->
        with :ok <- SelectionBinding.reject_conflict(opts, "codex", :model, model),
             :ok <- SelectionBinding.reject_conflict(opts, "codex", :permission_mode, permission) do
          :ok
        end
      end,
      reject_raw_arguments: fn opts ->
        SelectionBinding.reject_raw_arguments(Keyword.get(opts, :codex_args, []), "codex")
      end,
      finish: fn opts, model, _permission, permission_args ->
        {:ok,
         opts
         |> Keyword.put(:model, model)
         |> Keyword.put(:selection_permission_args, permission_args)}
      end
    })
  end

  @doc false
  def command(prompt, opts) do
    command_spec(nil, prompt, opts)
  end

  @doc false
  def continue_command(thread_id, prompt, opts) when is_binary(thread_id) do
    command_spec(thread_id, prompt, opts)
  end

  defp command_spec(thread_id, prompt, opts) do
    %{
      executable: Keyword.get(opts, :codex_executable, "codex"),
      args: arguments(thread_id, prompt, opts),
      session_id: Keyword.fetch!(opts, :session_id),
      stdin: :null,
      turn_deadline_ms: Keyword.get(opts, :turn_deadline_ms),
      cd: Keyword.fetch!(opts, :workspace).path
    }
    |> maybe_put(:env, Keyword.get(opts, :env))
  end

  @impl true
  def initial_state(thread_id), do: %{thread_id: thread_id, final_text: [], failed: nil}

  @impl true
  def consume(%{"type" => "thread.started", "thread_id" => id}, state)
      when is_binary(id),
      do: {%{state | thread_id: id}, []}

  def consume(%{"type" => "item.started", "item" => item} = wire, state) do
    if command_item?(item) do
      {state, [{"tool.call", tool_call_payload(item, wire)}]}
    else
      {state, []}
    end
  end

  def consume(%{"type" => "item.completed", "item" => item} = wire, state) do
    cond do
      command_item?(item) ->
        {state, [{"tool.result", tool_result_payload(item, wire)}]}

      match?(%{"type" => "agent_message", "text" => text} when is_binary(text), item) ->
        text = item["text"]

        payload = %{
          "raw" => %{
            "choices" => [
              %{
                "finish_reason" => "stop",
                "message" => %{"role" => "assistant", "content" => text}
              }
            ]
          },
          "wire" => wire
        }

        {%{state | final_text: [text | state.final_text]}, [{"llm.response", payload}]}

      true ->
        {state, []}
    end
  end

  def consume(%{"type" => "turn.completed"}, state), do: {%{state | failed: false}, []}
  def consume(%{"type" => "turn.failed"}, state), do: {%{state | failed: true}, []}
  def consume(_wire, state), do: {state, []}

  @impl true
  def outcome(0, %{failed: false, thread_id: thread_id, final_text: texts})
      when is_binary(thread_id),
      do: {:ok, thread_id, texts |> Enum.reverse() |> Enum.join(""), "stop"}

  def outcome(_status, %{failed: true, thread_id: thread_id}),
    do: {:error, :turn_failed, thread_id}

  def outcome(status, %{failed: false, thread_id: thread_id}),
    do: {:error, {:exit_status, status}, thread_id}

  def outcome(status, %{thread_id: thread_id}) when status != 0,
    do: {:error, {:exit_status, status}, thread_id}

  def outcome(status, %{thread_id: thread_id}),
    do: {:error, {:missing_result, status}, thread_id}

  @doc false
  def arguments(nil, prompt, opts), do: common_arguments(opts) ++ [prompt]

  def arguments(thread_id, prompt, opts),
    do: common_arguments(opts) ++ ["resume", thread_id, prompt]

  defp common_arguments(opts) do
    ["exec", "--json", "--model", Keyword.fetch!(opts, :model)] ++
      Keyword.fetch!(opts, :selection_permission_args) ++
      persona_arguments(opts) ++ Keyword.get(opts, :codex_args, [])
  end

  # Persona and orchestration-mode injection: codex has no
  # system-prompt flag, only `-c key=value` config overrides. `:layer` rides
  # `developer_instructions`; `:replace` needs a path — the snapshot prompt is
  # staged into a per-session temp file for `model_instructions_file`. A
  # failed staging write degrades to `:layer` rather than dropping the
  # instruction. The per-call system override outranks both injections
  # (resolved to no keys here; codex has no other system mechanism for it).
  defp persona_arguments(opts) do
    case OrchestrationMode.runner_injection(opts, Persona.injection(opts)) do
      %{mode: :replace, prompt: prompt} ->
        case stage_instructions_file(opts, prompt) do
          {:ok, path} -> ["-c", "model_instructions_file=#{inspect(path)}"]
          :error -> layer_arguments(prompt)
        end

      %{mode: :layer, prompt: prompt} ->
        layer_arguments(prompt)

      nil ->
        []
    end
  end

  defp layer_arguments(prompt), do: ["-c", "developer_instructions=#{inspect(prompt)}"]

  # Deterministic per session so `--resume` invocations overwrite the same
  # file with the same (immutable) snapshot text instead of accumulating
  # per-turn temp files. The hashed id keeps the path safe for any session id.
  @instructions_file_bytes 16

  defp stage_instructions_file(opts, prompt) do
    path = instructions_file_path(opts)

    case File.write(path, prompt) do
      :ok -> {:ok, path}
      {:error, _reason} -> :error
    end
  end

  @doc false
  def instructions_file_path(opts) do
    hash = :crypto.hash(:sha256, Keyword.get(opts, :session_id)) |> Base.encode16(case: :lower)

    Path.join(
      System.tmp_dir(),
      "stateagent-codex-persona-" <> binary_part(hash, 0, @instructions_file_bytes) <> ".md"
    )
  end

  defp permission_arguments(%{
         sandbox: "danger-full-access",
         approval_policy: "never",
         bypass: true
       }) do
    {:ok, ["--dangerously-bypass-approvals-and-sandbox"]}
  end

  defp permission_arguments(%{sandbox: sandbox, approval_policy: approval})
       when is_binary(sandbox) and sandbox != "" and is_binary(approval) and approval != "" do
    {:ok, ["--sandbox", sandbox, "-c", "approval_policy=#{inspect(approval)}"]}
  end

  defp permission_arguments(value),
    do: {:error, {:invalid_selection_provider_value, "codex", :permission_mode, value}}

  defp command_item?(%{"type" => type}),
    do: type in ["command_execution", "mcp_tool_call", "web_search"]

  defp command_item?(_item), do: false

  defp tool_call_payload(item, wire) do
    id = item["id"]

    %{
      "id" => id,
      "tool_use_id" => id,
      "name" => tool_name(item),
      "input" => tool_input(item),
      "wire" => wire
    }
  end

  defp tool_result_payload(item, wire) do
    %{
      "tool_use_id" => item["id"],
      "content" => tool_result_content(item),
      "is_error" => tool_error?(item),
      "wire" => wire
    }
  end

  defp tool_name(%{"type" => "command_execution"}), do: "command_execution"

  defp tool_name(%{"type" => "mcp_tool_call"} = item) do
    case {item["server"], item["tool"]} do
      {server, tool} when is_binary(server) and is_binary(tool) -> "#{server}.#{tool}"
      {_server, tool} when is_binary(tool) -> tool
      _other -> "mcp_tool_call"
    end
  end

  defp tool_name(%{"type" => "web_search"}), do: "web_search"

  defp tool_input(%{"type" => "command_execution"} = item),
    do: %{"command" => item["command"]}

  defp tool_input(%{"type" => "mcp_tool_call"} = item), do: item["arguments"] || %{}
  defp tool_input(%{"type" => "web_search"} = item), do: %{"query" => item["query"]}

  defp tool_result_content(%{"type" => "command_execution"} = item),
    do: item["aggregated_output"] || ""

  defp tool_result_content(%{"type" => "mcp_tool_call"} = item),
    do: item["result"] || item["error"] || ""

  defp tool_result_content(%{"type" => "web_search"} = item),
    do: item["results"] || %{"query" => item["query"]}

  defp tool_error?(%{"type" => "command_execution"} = item) do
    exit_code = item["exit_code"]
    (is_integer(exit_code) and exit_code != 0) or item["status"] == "failed"
  end

  defp tool_error?(%{"type" => "mcp_tool_call"} = item),
    do: not is_nil(item["error"]) or item["status"] == "failed"

  defp tool_error?(item), do: item["status"] == "failed"

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
