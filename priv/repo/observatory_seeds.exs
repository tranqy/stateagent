# Seeds realistic demo sessions for the Observatory, emitting through the
# event spine (never writing rows directly) with exactly the payload shapes
# Stateagent.Agent.Loop produces against an OpenAI-compatible chat-completions
# API (Fireworks). Idempotent — sessions already in the log are skipped.
# Run with:
#
#     mix run priv/repo/observatory_seeds.exs

alias Stateagent.Events

model = "accounts/fireworks/models/kimi-k2-instruct-0905"

request_body = fn prompt ->
  %{
    "model" => model,
    "max_tokens" => 1024,
    "tools" => [
      %{"type" => "function", "function" => %{"name" => "bash"}},
      %{"type" => "function", "function" => %{"name" => "read_file"}},
      %{"type" => "function", "function" => %{"name" => "list_dir"}}
    ],
    "messages" => [%{"role" => "user", "content" => prompt}]
  }
end

emit! = fn session_id, type, payload ->
  {:ok, _event} = Events.emit(session_id, type, payload)
end

seed = fn session_id, fun ->
  case Events.list_session(session_id) do
    [] ->
      fun.()
      IO.puts("seeded #{session_id}")

    _events ->
      IO.puts("skipping #{session_id} (already seeded)")
  end
end

# A complete two-turn tool-using session.
tokyo = "sess-demo-tokyo"

seed.(tokyo, fn ->
  prompt = "What time is it in Tokyo?"

  emit!.(tokyo, "session.started", %{
    "prompt" => prompt,
    "model" => model,
    "max_tokens" => 1024,
    "max_turns" => 25
  })

  emit!.(tokyo, "llm.request", %{"raw" => request_body.(prompt), "turn" => 1})

  emit!.(tokyo, "llm.response", %{
    "raw" => %{
      "id" => "chatcmpl-demo-1",
      "object" => "chat.completion",
      "model" => model,
      "choices" => [
        %{
          "index" => 0,
          "finish_reason" => "tool_calls",
          "message" => %{
            "role" => "assistant",
            "content" => "I'll check the current time in Tokyo.",
            "tool_calls" => [
              %{
                "id" => "call_demo_01",
                "type" => "function",
                "function" => %{
                  "name" => "bash",
                  "arguments" => ~s({"command":"TZ=Asia/Tokyo date"})
                }
              }
            ]
          }
        }
      ],
      "usage" => %{"prompt_tokens" => 420, "completion_tokens" => 58, "total_tokens" => 478}
    },
    "turn" => 1
  })

  emit!.(tokyo, "tool.call", %{
    "id" => "call_demo_01",
    "name" => "bash",
    "input" => %{"command" => "TZ=Asia/Tokyo date"}
  })

  # A visible tool latency for the stats view.
  Process.sleep(120)

  emit!.(tokyo, "tool.result", %{
    "tool_use_id" => "call_demo_01",
    "name" => "bash",
    "content" => "Sun Aug 24 22:14:03 JST 2026",
    "is_error" => false
  })

  emit!.(tokyo, "llm.request", %{"raw" => request_body.(prompt), "turn" => 2})

  emit!.(tokyo, "llm.response", %{
    "raw" => %{
      "id" => "chatcmpl-demo-2",
      "object" => "chat.completion",
      "model" => model,
      "choices" => [
        %{
          "index" => 0,
          "finish_reason" => "stop",
          "message" => %{
            "role" => "assistant",
            "content" => "It's 10:14 PM in Tokyo right now."
          }
        }
      ],
      "usage" => %{"prompt_tokens" => 510, "completion_tokens" => 24, "total_tokens" => 534}
    },
    "turn" => 2
  })

  emit!.(tokyo, "session.ended", %{
    "stop_reason" => "stop",
    "final_text" => "It's 10:14 PM in Tokyo right now."
  })
end)

# A session that dies mid-flight: trailing error, no session.ended.
overloaded = "sess-demo-error"

seed.(overloaded, fn ->
  prompt = "Summarize the repo"

  emit!.(overloaded, "session.started", %{
    "prompt" => prompt,
    "model" => model,
    "max_tokens" => 1024,
    "max_turns" => 25
  })

  emit!.(overloaded, "llm.request", %{"raw" => request_body.(prompt), "turn" => 1})

  emit!.(overloaded, "error", %{
    "stage" => "llm.request",
    "turn" => 1,
    "reason" => %{
      "kind" => "api_error",
      "status" => 429,
      "body" => %{"error" => %{"message" => "rate limit exceeded"}}
    }
  })
end)

# A still-running session (started + request, nothing terminal yet).
running = "sess-demo-running"

seed.(running, fn ->
  prompt = "List the files in the project"

  emit!.(running, "session.started", %{
    "prompt" => prompt,
    "model" => model,
    "max_tokens" => 1024,
    "max_turns" => 25
  })

  emit!.(running, "llm.request", %{"raw" => request_body.(prompt), "turn" => 1})
end)
