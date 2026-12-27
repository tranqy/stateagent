defmodule Stateagent.Browser.PermissionPolicyTest do
  use ExUnit.Case, async: true

  alias Stateagent.Browser.PermissionPolicy

  test "requires session authority, proposals and leases" do
    denied = PermissionPolicy.decide("browser_status", %{}, context(false, false, false))
    refute denied.allowed?

    denied = PermissionPolicy.decide("browser_attach", %{}, context(true, false, false))
    assert denied.reason == "attach_proposal_required"

    denied = PermissionPolicy.decide("browser_snapshot", %{}, context(true, false, false))
    assert denied.reason == "valid_lease_required"
  end

  test "navigation records an absolute credential-free destination and origin" do
    allowed =
      PermissionPolicy.decide(
        "browser_navigate",
        %{"url" => "https://example.com/path"},
        context(true, true, false)
      )

    assert allowed.allowed?
    assert allowed.origin == "https://example.com"
    assert allowed.destination == "https://example.com/path"

    sanitized =
      PermissionPolicy.decide(
        "browser_navigate",
        %{"url" => "https://example.com/path?token=QUERY-SECRET&ok=value#FRAGMENT-SECRET"},
        context(true, true, false)
      )

    assert sanitized.allowed?
    assert sanitized.destination =~ "token=%5BREDACTED%5D"
    refute sanitized.destination =~ "QUERY-SECRET"
    refute sanitized.destination =~ "FRAGMENT-SECRET"

    refute PermissionPolicy.decide(
             "browser_navigate",
             %{"url" => "https://user:secret@example.com/"},
             context(true, true, false)
           ).allowed?
  end

  test "an expired attach proposal denies with the precise expiry reason" do
    denied =
      PermissionPolicy.decide("browser_attach", %{}, context(true, false, false, true))

    refute denied.allowed?
    assert denied.reason == "attach_proposal_expired"
  end

  defp context(session, lease, proposal, expired \\ false),
    do: %{
      session_authorized?: session,
      lease_valid?: lease,
      proposal_valid?: proposal,
      proposal_expired?: expired
    }
end
