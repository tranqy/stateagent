defmodule Stateagent.Browser.PermissionPolicy do
  @moduledoc "Explicit Phase-0 authorization policy for browser-host dispatch."

  alias Stateagent.Browser.WireEvidence

  def decide(operation, params, context) do
    cond do
      not context.session_authorized? ->
        deny("session_authority_required")

      operation == "browser_attach" and not context.proposal_valid? ->
        if context.proposal_expired?,
          do: deny("attach_proposal_expired"),
          else: deny("attach_proposal_required")

      operation != "browser_attach" and operation != "browser_status" and not context.lease_valid? ->
        deny("valid_lease_required")

      operation == "browser_navigate" ->
        navigate(params)

      operation in ~w(browser_status browser_attach browser_detach browser_snapshot browser_screenshot) ->
        allow("phase0_operation_allowed")

      true ->
        deny("operation_not_allowed")
    end
  end

  defp navigate(%{"url" => url}) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, userinfo: nil}
      when scheme in ["http", "https"] and is_binary(host) ->
        destination = WireEvidence.sanitize(%{"url" => url}).value["url"]

        %{
          allowed?: true,
          reason: "lease_and_destination_allowed",
          destination: destination,
          origin: scheme <> "://" <> host
        }

      _ ->
        deny("absolute_credential_free_http_url_required")
    end
  end

  defp navigate(_), do: deny("absolute_credential_free_http_url_required")
  defp allow(reason), do: %{allowed?: true, reason: reason}
  defp deny(reason), do: %{allowed?: false, reason: reason}
end
