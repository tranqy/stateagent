defmodule Stateagent.LLM.SystemOne do
  @moduledoc """
  Thin Req client for the decision-model API `POST /v1/systemone`, which
  Jev (TypeSafe) defines and Kev (open weights) implements.

  A request carries a `state`, a `model` and named `questions`. Each question
  has a `type` (`noul` for yes/no, `choice` or `score`), optional
  `instructions` and `criteria`. The response carries `answers`, keyed by
  question id. A `noul` answer's `"noul"` field is the probability of yes.
  See `docs/research/decision-models-for-compaction.md`.

  Like `Stateagent.LLM.ChatCompletions`, this module is deliberately dumb: it
  POSTs a fully built body and returns the decoded response. It never retries.

  ## Settings

  `post/2` takes a keyword list, normally the seam judge's settings
  (`Stateagent.Runner.Native.SeamJudge`):

    * `:base_url` (required): the server root, e.g. `http://127.0.0.1:8009`
      for a local Kev. The path `/v1/systemone` is appended.
    * `:api_key`: sent as `Authorization: Bearer <key>` when present. A local
      Kev without `KEV_API_KEY` needs none.
    * `:timeout_ms`: connect and receive timeout (default #{2_000}).
    * `:plug`: a Req plug. Tests set `plug: {Req.Test, #{inspect(__MODULE__)}}`
      in `config :stateagent, :seam_judge` so no request reaches the network.
  """

  @path "/v1/systemone"
  @default_timeout_ms 2_000

  @doc """
  POSTs `body` (string-keyed map, sent verbatim as JSON).

  Returns `{:ok, response_body}` for a 2xx response,
  `{:error, {:api_error, status, body}}` otherwise,
  `{:error, :missing_base_url}` without a `:base_url`, or
  `{:error, exception}` on a transport failure or timeout.
  """
  @spec post(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def post(body, settings) when is_map(body) do
    case settings[:base_url] do
      base_url when is_binary(base_url) and base_url != "" ->
        timeout = settings[:timeout_ms] || @default_timeout_ms

        [
          base_url: base_url,
          url: @path,
          method: :post,
          json: body,
          headers: auth_headers(settings[:api_key]),
          receive_timeout: timeout,
          connect_options: [timeout: timeout],
          retry: false
        ]
        |> maybe_put_plug(settings[:plug])
        |> Req.new()
        |> Req.request()
        |> handle_result()

      _missing ->
        {:error, :missing_base_url}
    end
  end

  defp auth_headers(key) when is_binary(key) and key != "",
    do: [{"authorization", "Bearer " <> key}]

  defp auth_headers(_key), do: []

  defp maybe_put_plug(req_opts, nil), do: req_opts
  defp maybe_put_plug(req_opts, plug), do: Keyword.put(req_opts, :plug, plug)

  defp handle_result({:ok, %Req.Response{status: status, body: body}})
       when status in 200..299 and is_map(body),
       do: {:ok, body}

  defp handle_result({:ok, %Req.Response{status: status, body: body}}),
    do: {:error, {:api_error, status, body}}

  defp handle_result({:error, exception}), do: {:error, exception}
end
