defmodule Stateagent.Runner.OpenCode do
  @moduledoc """
  Stable runner lifecycle for an already-running `opencode serve` server.

  OpenCode owns conversation state, tools, and its configured permissions.
  Provider-specific HTTP construction and decoding live in
  `Stateagent.Runner.OpenCode.Provider`.
  """

  @behaviour Stateagent.Runner

  alias Stateagent.Events
  alias Stateagent.Redaction
  alias Stateagent.Runner.OpenCode.Discovery
  alias Stateagent.Runner.OpenCode.Provider
  alias Stateagent.Runner.OpenCode.Server

  @default_base_url "http://127.0.0.1:4096"
  @exchange_receive_timeout_ms 120_000

  @impl true
  def capabilities(opts), do: Discovery.capabilities(opts)

  @impl true
  def first_turn(prompt, opts) do
    case Provider.bind_selections(opts) do
      {:ok, opts} -> first_turn_bound(prompt, opts)
      {:error, reason} -> selection_error(reason, opts)
    end
  end

  defp first_turn_bound(prompt, opts) do
    with {:ok, _workspace_path} <- validate_workspace(opts),
         {:ok, _server} <- ensure_server(opts),
         {:ok, started} <- emit("turn.started", %{"turn" => turn(opts)}, opts),
         {:ok, create_body, create_event} <-
           exchange(Provider.create(opts), opts, started.event_id),
         {:ok, handle} <- Provider.session_handle(create_body),
         {:ok, request_event} <- emit_prompt_request(prompt, opts, create_event.event_id),
         {:ok, response, raw_event} <-
           exchange(Provider.prompt(handle, prompt, opts), opts, request_event.event_id) do
      finish(handle, response, opts, raw_event.event_id)
    else
      {:error, reason, cause} -> fail(reason, opts, cause)
      {:error, reason} -> fail(reason, opts, Keyword.get(opts, :causation_id))
    end
  end

  @impl true
  def continue_turn(handle, message, opts) when is_binary(handle) do
    case Provider.bind_selections(opts) do
      {:ok, opts} -> continue_turn_bound(handle, message, opts)
      {:error, reason} -> selection_error(reason, opts, handle)
    end
  end

  defp continue_turn_bound(handle, message, opts) do
    with {:ok, _workspace_path} <- validate_workspace(opts),
         {:ok, started} <- emit("turn.started", %{"turn" => turn(opts)}, opts),
         {:ok, request_event} <- emit_prompt_request(message, opts, started.event_id),
         {:ok, response, raw_event} <-
           exchange(Provider.prompt(handle, message, opts), opts, request_event.event_id) do
      finish(handle, response, opts, raw_event.event_id)
    else
      {:error, reason, cause} -> fail(reason, opts, cause, handle)
      {:error, reason} -> fail(reason, opts, Keyword.get(opts, :causation_id), handle)
    end
  end

  @impl true
  def recoverable?(_reason), do: false

  # The conversation lives in the OpenCode server behind its session id. The
  # log's messages cannot replace it, and nothing checks that a recorded id is
  # still valid, so a dead session is not resumed.
  @doc false
  def resumable?, do: false

  defp emit_prompt_request(text, opts, cause) do
    emit(
      "llm.request",
      %{
        "turn" => turn(opts),
        "raw" => %{"messages" => [%{"role" => "user", "content" => text}]}
      },
      opts,
      cause
    )
  end

  defp exchange(request, opts, cause) do
    url = base_url(opts) <> request.path

    raw_request = %{
      "direction" => "request",
      "method" => request.method |> Atom.to_string() |> String.upcase(),
      "url" => url,
      "headers" => request.headers,
      "body" => request.body
    }

    {:ok, request_event} =
      emit(
        "runner.raw",
        %{"runner" => "opencode", "raw" => raw_request},
        opts,
        cause
      )

    req_opts =
      [
        method: request.method,
        url: url,
        headers: Map.to_list(request.headers),
        json: request.body,
        # Turn-length requests: socket silence past this budget is an error
        # instead of a hung turn (matches the native client's 120s
        # receive_timeout). Overridable per-request via :req_options.
        receive_timeout: @exchange_receive_timeout_ms,
        # OpenCode owns the conversation: a blind retry of a prompt POST
        # could double-send a message. Retries stay a caller decision.
        retry: false
      ] ++
        Keyword.get(opts, :req_options, [])

    case Req.request(req_opts) do
      {:ok, %Req.Response{} = response} ->
        raw_response = %{
          "direction" => "response",
          "status" => response.status,
          "headers" => normalize_headers(response.headers),
          "body" => response.body
        }

        {:ok, response_event} =
          emit(
            "runner.raw",
            %{"runner" => "opencode", "raw" => raw_response},
            opts,
            request_event.event_id
          )

        if response.status in 200..299 do
          {:ok, response.body, response_event}
        else
          {:error, {:http_error, response.status, response.body}, response_event.event_id}
        end

      {:error, exception} ->
        {:error, {:transport_error, exception}, request_event.event_id}
    end
  end

  defp finish(handle, response, opts, cause) do
    {provider_state, normalized_events} =
      Provider.consume(
        %{"operation" => "session.prompt", "body" => response, "opts" => opts},
        Provider.initial_state(handle)
      )

    {cause, _events} =
      Enum.reduce(normalized_events, {cause, []}, fn {type, payload}, {event_cause, events} ->
        {:ok, event} = emit(type, payload, opts, event_cause)
        {event.event_id, [event | events]}
      end)

    case Provider.outcome(0, provider_state) do
      {:ok, ^handle, final_text, stop_reason} ->
        {:ok, _completed} =
          emit(
            "turn.completed",
            %{
              "turn" => turn(opts),
              "final_text" => final_text,
              "stop_reason" => stop_reason
            },
            opts,
            cause
          )

        {:ok,
         %{
           session_id: Keyword.fetch!(opts, :session_id),
           runner_state: handle,
           final_text: final_text,
           stop_reason: stop_reason,
           turn: turn(opts)
         }}

      {:error, reason, ^handle} ->
        fail(reason, opts, cause, handle)
    end
  end

  defp fail(reason, opts, cause, handle \\ nil) do
    {:ok, _error} =
      emit(
        "error",
        %{"stage" => "opencode", "turn" => turn(opts), "reason" => inspect(reason)},
        opts,
        cause
      )

    if handle, do: {:error, reason, handle}, else: {:error, reason}
  end

  defp selection_error(reason, opts, handle \\ nil) do
    {:ok, _error} =
      emit(
        "error",
        %{
          "stage" => "opencode.selection",
          "turn" => turn(opts),
          "reason" => "selection_policy_rejected"
        },
        opts,
        Keyword.get(opts, :causation_id)
      )

    if handle, do: {:error, reason, handle}, else: {:error, reason}
  end

  defp emit(type, payload, opts, cause \\ nil) do
    actor_type = if type == "llm.response", do: :agent, else: :runner

    actor_id =
      if actor_type == :agent,
        do: "opencode",
        else: Keyword.get(opts, :runner_id, "opencode")

    Events.emit(Keyword.fetch!(opts, :session_id), type, Redaction.event_payload(type, payload),
      causation_id: cause || Keyword.get(opts, :causation_id),
      correlation_id: Keyword.get(opts, :correlation_id),
      provenance:
        Events.provenance(actor_type, actor_id,
          initiated_by: Events.actor(:user, "operator"),
          runner: Events.actor(:runner, "opencode")
        )
    )
  end

  defp normalize_headers(headers),
    do: Map.new(headers, fn {name, values} -> {name, List.wrap(values)} end)

  defp base_url(opts),
    do: opts |> Keyword.get(:base_url, @default_base_url) |> String.trim_trailing("/")

  defp turn(opts), do: Keyword.get(opts, :turn, 1)

  defp validate_workspace(opts) do
    path = Keyword.fetch!(opts, :workspace).path

    case File.stat(path) do
      {:ok, %File.Stat{type: :directory, access: access}} when access in [:read, :read_write] ->
        {:ok, path}

      {:ok, %File.Stat{type: :directory}} ->
        {:error, {:invalid_workspace, path, :inaccessible}}

      {:ok, _stat} ->
        {:error, {:invalid_workspace, path, :not_directory}}

      {:error, reason} ->
        {:error, {:invalid_workspace, path, reason}}
    end
  end

  defp ensure_server(opts) do
    if Keyword.has_key?(opts, :req_options) or Keyword.has_key?(opts, :base_url) do
      {:ok, :caller_managed}
    else
      Server.ensure_available()
    end
  end
end
