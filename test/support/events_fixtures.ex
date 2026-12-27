defmodule Stateagent.EventsFixtures do
  @moduledoc """
  Seeds realistic event sequences through `Stateagent.Events.emit/3`,
  mirroring exactly the payload shapes `Stateagent.Agent.Loop` produces
  against an OpenAI-compatible chat-completions API. Returns the session id.
  """

  alias Stateagent.Events

  @model "accounts/fireworks/models/kimi-k3"

  def unique_session_id,
    do: "sess-test-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

  @doc """
  A complete one-turn, two-round session that was then closed: prompt →
  text + tool_calls → tool round-trip → final text → turn.completed →
  session.ended (closed). Token usage: input 420+510=930, output 58+24=82.
  """
  def seed_completed_session(session_id \\ unique_session_id()) do
    prompt = "What time is it in Tokyo?"

    {:ok, _} =
      Events.emit(session_id, "session.started", %{
        "prompt" => prompt,
        "model" => @model,
        "max_tokens" => 1024,
        "max_turns" => 10
      })

    {:ok, _} = Events.emit(session_id, "turn.started", %{"turn" => 1})

    {:ok, _} =
      Events.emit(session_id, "llm.request", %{
        "raw" => request_body(prompt),
        "turn" => 1,
        "round" => 1
      })

    {:ok, _} =
      Events.emit(session_id, "llm.response", %{
        "raw" => %{
          "id" => "chatcmpl-fixture-1",
          "object" => "chat.completion",
          "model" => @model,
          "choices" => [
            %{
              "index" => 0,
              "finish_reason" => "tool_calls",
              "message" => %{
                "role" => "assistant",
                "content" => "I'll check the current time in Tokyo.",
                "tool_calls" => [
                  %{
                    "id" => "call_01",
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
        "turn" => 1,
        "round" => 1
      })

    {:ok, _} =
      Events.emit(session_id, "tool.call", %{
        "id" => "call_01",
        "name" => "bash",
        "input" => %{"command" => "TZ=Asia/Tokyo date"}
      })

    {:ok, _} =
      Events.emit(session_id, "tool.result", %{
        "tool_use_id" => "call_01",
        "name" => "bash",
        "content" => "Sun Aug 24 22:14:03 JST 2026",
        "is_error" => false
      })

    {:ok, _} =
      Events.emit(session_id, "llm.request", %{
        "raw" => request_body(prompt),
        "turn" => 1,
        "round" => 2
      })

    {:ok, _} =
      Events.emit(session_id, "llm.response", %{
        "raw" => %{
          "id" => "chatcmpl-fixture-2",
          "object" => "chat.completion",
          "model" => @model,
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
        "turn" => 1,
        "round" => 2
      })

    {:ok, _} =
      Events.emit(session_id, "turn.completed", %{
        "turn" => 1,
        "stop_reason" => "stop",
        "final_text" => "It's 10:14 PM in Tokyo right now.",
        "usage" => %{"input_tokens" => 930, "output_tokens" => 82, "rounds" => 2}
      })

    {:ok, _} =
      Events.emit(session_id, "session.ended", %{
        "reason" => "closed",
        "stop_reason" => "closed"
      })

    session_id
  end

  @doc """
  A session idle between turns: one completed turn, no terminal event.
  With no live process registered for the id, the Observatory renders it
  as stale. Token usage: input 420, output 58.
  """
  def seed_idle_session(session_id \\ unique_session_id()) do
    prompt = "Say hello"
    workspace = Path.join(Stateagent.Repository.temporary_root(), session_id)
    File.mkdir_p!(workspace)

    {:ok, _} =
      Events.emit(session_id, "workspace.resolved", %{
        "schema_version" => 1,
        "kind" => "temporary",
        "path" => workspace,
        "project_id" => nil
      })

    {:ok, _} =
      Events.emit(session_id, "session.started", %{
        "prompt" => prompt,
        "model" => @model,
        "max_tokens" => 1024,
        "max_turns" => 10
      })

    {:ok, _} = Events.emit(session_id, "turn.started", %{"turn" => 1})

    {:ok, _} =
      Events.emit(session_id, "llm.request", %{
        "raw" => request_body(prompt),
        "turn" => 1,
        "round" => 1
      })

    {:ok, _} =
      Events.emit(session_id, "llm.response", %{
        "raw" => %{
          "id" => "chatcmpl-fixture-idle",
          "object" => "chat.completion",
          "model" => @model,
          "choices" => [
            %{
              "index" => 0,
              "finish_reason" => "stop",
              "message" => %{"role" => "assistant", "content" => "Hello!"}
            }
          ],
          "usage" => %{"prompt_tokens" => 420, "completion_tokens" => 58, "total_tokens" => 478}
        },
        "turn" => 1,
        "round" => 1
      })

    {:ok, _} =
      Events.emit(session_id, "turn.completed", %{
        "turn" => 1,
        "stop_reason" => "stop",
        "final_text" => "Hello!",
        "usage" => %{"input_tokens" => 420, "output_tokens" => 58, "rounds" => 1}
      })

    session_id
  end

  @doc "A session that dies mid-flight: trailing `error`, no `session.ended`."
  def seed_error_session(session_id \\ unique_session_id()) do
    {:ok, _} =
      Events.emit(session_id, "session.started", %{
        "prompt" => "Summarize the repo",
        "model" => @model,
        "max_tokens" => 1024,
        "max_turns" => 10
      })

    {:ok, _} = Events.emit(session_id, "turn.started", %{"turn" => 1})

    {:ok, _} =
      Events.emit(session_id, "llm.request", %{
        "raw" => request_body("Summarize the repo"),
        "turn" => 1,
        "round" => 1
      })

    {:ok, _} =
      Events.emit(session_id, "error", %{
        "stage" => "llm.request",
        "turn" => 1,
        "round" => 1,
        "reason" => %{
          "kind" => "api_error",
          "status" => 429,
          "body" => %{"error" => %{"message" => "rate limit exceeded"}}
        }
      })

    session_id
  end

  @doc "A still-running session: started + first request, nothing terminal."
  def seed_running_session(session_id \\ unique_session_id()) do
    {:ok, _} =
      Events.emit(session_id, "session.started", %{
        "prompt" => "List the files in the project",
        "model" => @model,
        "max_tokens" => 1024,
        "max_turns" => 10
      })

    {:ok, _} = Events.emit(session_id, "turn.started", %{"turn" => 1})

    {:ok, _} =
      Events.emit(session_id, "llm.request", %{
        "raw" => request_body("List the files in the project"),
        "turn" => 1,
        "round" => 1
      })

    session_id
  end

  defp request_body(prompt) do
    %{
      "model" => @model,
      "max_tokens" => 1024,
      "tools" => [
        %{"type" => "function", "function" => %{"name" => "bash"}},
        %{"type" => "function", "function" => %{"name" => "read_file"}},
        %{"type" => "function", "function" => %{"name" => "list_dir"}}
      ],
      "messages" => [%{"role" => "user", "content" => prompt}]
    }
  end
end
