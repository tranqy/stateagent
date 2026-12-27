defmodule Stateagent.Runner.OpenCode.Provider do
  @moduledoc "Volatile mapping for OpenCode's documented server HTTP protocol."

  @behaviour Stateagent.Runner.Provider

  alias Stateagent.Agent.OrchestrationMode
  alias Stateagent.Runner.Persona
  alias Stateagent.Runner.SelectionBinding

  @type request :: %{method: atom(), path: String.t(), headers: map(), body: map()}

  @impl true
  def initial_state(handle),
    do: %{handle: handle, final_text: "", stop_reason: nil, error: nil, opts: []}

  @doc false
  def bind_selections(opts) do
    SelectionBinding.bind(opts, "opencode", %{
      validate_model: &validate_model/1,
      validate_permission: &validate_permission/1,
      reject_conflicts: fn opts, model, _permission ->
        with :ok <- reject_model_conflict(opts, model),
             :ok <- reject_permission_conflicts(opts) do
          :ok
        end
      end,
      reject_raw_arguments: fn opts ->
        reject_request_body_conflicts(Keyword.get(opts, :req_options, []))
      end,
      finish: fn opts, model, _permission, _derived -> {:ok, Keyword.put(opts, :model, model)} end
    })
  end

  @impl true
  def consume(%{"operation" => "session.prompt", "body" => body, "opts" => opts}, state) do
    case normalize_prompt(body, opts) do
      {:ok, result} ->
        {%{state | final_text: result.final_text, stop_reason: result.stop_reason},
         [result.event]}

      {:error, reason} ->
        {%{state | error: reason}, []}
    end
  end

  def consume(_wire, state), do: {state, []}

  @impl true
  def outcome(0, %{error: nil, handle: handle, final_text: text, stop_reason: stop_reason})
      when is_binary(handle) and not is_nil(stop_reason),
      do: {:ok, handle, text, stop_reason}

  def outcome(0, %{error: reason, handle: handle}) when not is_nil(reason),
    do: {:error, reason, handle}

  def outcome(status, %{handle: handle}), do: {:error, {:http_status, status}, handle}

  @spec create(keyword()) :: request()
  def create(opts) do
    %{
      method: :post,
      path: create_path(opts),
      headers: %{"content-type" => "application/json"},
      body:
        %{}
        |> maybe_put("title", Keyword.get(opts, :title))
        |> maybe_put("model", session_model(opts))
    }
  end

  @spec prompt(String.t(), String.t(), keyword()) :: request()
  def prompt(open_code_session_id, text, opts) do
    %{
      method: :post,
      path: "/session/#{URI.encode_www_form(open_code_session_id)}/message",
      headers: %{"content-type" => "application/json"},
      body:
        %{"parts" => [%{"type" => "text", "text" => text}]}
        |> maybe_put("system", system_field(opts))
        |> maybe_put("model", model(opts))
    }
  end

  # Persona and orchestration-mode injection: OpenCode
  # assembles the agent/provider prompt and instruction context ahead of the
  # per-message `system` field server-side, so the field is strictly appended.
  # Persona `:replace` degrades to `:layer` here. The per-call system override
  # outranks both injections; `false` omits the field.
  defp system_field(opts) do
    case OrchestrationMode.runner_injection(opts, Persona.injection(opts)) do
      %{prompt: prompt} -> prompt
      nil -> override_system(opts)
    end
  end

  defp override_system(opts) do
    case Keyword.get(opts, :system) do
      system when is_binary(system) -> system
      _other -> nil
    end
  end

  @spec session_handle(term()) :: {:ok, String.t()} | {:error, term()}
  def session_handle(%{"id" => id}) when is_binary(id), do: {:ok, id}
  def session_handle(body), do: {:error, {:invalid_session_response, body}}

  @spec normalize_prompt(term(), keyword()) ::
          {:ok, %{final_text: String.t(), stop_reason: term(), event: {String.t(), map()}}}
          | {:error, term()}
  def normalize_prompt(%{"info" => %{"error" => error}}, _opts) when not is_nil(error),
    do: {:error, {:open_code_error, error}}

  def normalize_prompt(%{"parts" => parts} = response, opts) when is_list(parts) do
    text =
      parts
      |> Enum.filter(&(&1["type"] == "text" and is_binary(&1["text"])))
      |> Enum.map_join("", & &1["text"])

    stop_reason = get_in(response, ["info", "finish"]) || "stop"

    normalized = %{
      "choices" => [
        %{
          "finish_reason" => stop_reason,
          "message" => %{"role" => "assistant", "content" => text}
        }
      ],
      "usage" => normalize_usage(get_in(response, ["info", "tokens"]))
    }

    {:ok,
     %{
       final_text: text,
       stop_reason: stop_reason,
       event: {"llm.response", %{"turn" => Keyword.get(opts, :turn, 1), "raw" => normalized}}
     }}
  end

  def normalize_prompt(response, _opts), do: {:error, {:invalid_prompt_response, response}}

  defp normalize_usage(tokens) when is_map(tokens) do
    input = tokens["input"] || 0
    output = tokens["output"] || 0

    %{
      "prompt_tokens" => input,
      "completion_tokens" => output,
      "total_tokens" => input + output
    }
  end

  defp normalize_usage(_tokens), do: %{}

  defp create_path(opts) do
    directory = Keyword.fetch!(opts, :workspace).path
    "/session?" <> URI.encode_query(%{"directory" => directory})
  end

  # Creating a session takes `id` where a message takes `modelID`.
  defp session_model(opts) do
    case model(opts) do
      %{"providerID" => provider_id, "modelID" => model_id} ->
        %{"providerID" => provider_id, "id" => model_id}

      nil ->
        nil
    end
  end

  defp model(opts) do
    case Keyword.get(opts, :model) do
      {provider_id, model_id} -> %{"providerID" => provider_id, "modelID" => model_id}
      %{"providerID" => _, "modelID" => _} = model -> model
      _other -> nil
    end
  end

  defp validate_model(%{"providerID" => provider, "modelID" => model})
       when is_binary(provider) and provider != "" and is_binary(model) and model != "",
       do: :ok

  defp validate_model(model),
    do: {:error, {:invalid_selection_provider_value, "opencode", :model, model}}

  defp validate_permission(nil), do: :ok

  defp validate_permission(permission),
    do: {:error, {:invalid_selection_provider_value, "opencode", :permission_mode, permission}}

  defp reject_model_conflict(opts, selected) do
    case Keyword.fetch(opts, :model) do
      :error ->
        :ok

      {:ok, ^selected} ->
        :ok

      {:ok, legacy} ->
        {:error, {:selection_option_conflict, "opencode", :model, selected, legacy}}
    end
  end

  defp reject_permission_conflicts(opts) do
    case Enum.find([:permission, :permissions, :permission_mode], &Keyword.has_key?(opts, &1)) do
      nil ->
        :ok

      key ->
        {:error,
         {:selection_option_conflict, "opencode", key, :provider_managed, Keyword.get(opts, key)}}
    end
  end

  defp reject_request_body_conflicts(req_options) when is_list(req_options) do
    case Enum.find([:json, :body, :form, :form_multipart], &Keyword.has_key?(req_options, &1)) do
      nil -> :ok
      key -> {:error, {:selection_raw_argument_conflict, "opencode", {:req_options, key}}}
    end
  end

  defp reject_request_body_conflicts(req_options),
    do: {:error, {:invalid_runner_arguments, "opencode", req_options}}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
