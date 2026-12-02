defmodule FluxValeWeb.Plugs.RouteNoindexTest do
  @moduledoc false

  # #962: the six auth/form routes noindex on EVERY host. Every test
  # here rides the canonical host explicitly — SeoNoindex is a no-op on
  # fluxvale.com, so these asserts can only pass through RouteNoindex.
  # Both signals per route: the X-Robots-Tag header on the initial HTTP
  # response and the meta in the served HTML.

  use FluxValeWeb.ConnCase, async: false

  import FluxVale.TestSupport.OAuthFixtures

  alias FluxVale.TestSupport.SessionHelpers

  # The meta the root layout's seo tags render off the :robots_noindex
  # assign the plug sets.
  @meta ~s(name="robots" content="noindex, nofollow")
  @header ["noindex, nofollow"]

  test "GET /sign-in noindexes on the canonical host", %{conn: conn} do
    conn = get(%{conn | host: "fluxvale.com"}, ~p"/sign-in")
    html = html_response(conn, 200)

    assert get_resp_header(conn, "x-robots-tag") == @header
    assert html =~ @meta
  end

  # The code step bounces a direct hit with no pending request back to
  # /sign-in (#219) — carry the address in the session exactly like the
  # native fallback's PRG landing does, so the route's own HTML renders.
  test "GET /sign-in/code noindexes on the canonical host", %{conn: conn} do
    code_step =
      init_test_session(%{conn | host: "fluxvale.com"}, %{
        "sign_in_email" => "waiting@example.com"
      })

    conn = get(code_step, ~p"/sign-in/code")

    html = html_response(conn, 200)

    assert get_resp_header(conn, "x-robots-tag") == @header
    assert html =~ @meta
  end

  test "GET /invites/accept noindexes on the canonical host", %{conn: conn} do
    conn = get(%{conn | host: "fluxvale.com"}, ~p"/invites/accept")
    html = html_response(conn, 200)

    assert get_resp_header(conn, "x-robots-tag") == @header
    assert html =~ @meta
  end

  # The audit script's status-aware rule: a redirecting noindex route
  # still carries the header. /sign-in/code bounces a direct hit with
  # no pending request to /sign-in (#219) — the plug has already run by
  # the time the redirect halts the conn.
  test "GET /sign-in/code without a pending request redirects, still noindex", %{conn: conn} do
    conn = get(%{conn | host: "fluxvale.com"}, ~p"/sign-in/code")

    assert redirected_to(conn) == ~p"/sign-in"
    assert get_resp_header(conn, "x-robots-tag") == @header
  end

  test "GET /feedback/new noindexes on the canonical host", %{conn: conn} do
    conn = get(%{conn | host: "fluxvale.com"}, ~p"/feedback/new")
    html = html_response(conn, 200)

    assert get_resp_header(conn, "x-robots-tag") == @header
    assert html =~ @meta
  end

  # The consent card is the route's 200 shape (anonymous visitors
  # redirect to /sign-in, invalid requests render the 400 error card) —
  # a registered client plus a session gets there.
  test "GET /oauth/authorize noindexes the consent card on the canonical host", %{conn: conn} do
    client = client!()
    canonical = %{conn | host: "fluxvale.com"}
    signed = SessionHelpers.sign_in(canonical, user!())

    params = %{
      "client_id" => client.client_id,
      "redirect_uri" => redirect_uri(),
      "response_type" => "code",
      "scope" => "instances:read",
      "code_challenge" => challenge(verifier()),
      "code_challenge_method" => "S256",
      "resource" => resource(),
      "state" => "state-noindex"
    }

    conn = get(signed, "/oauth/authorize?" <> URI.encode_query(params))
    html = html_response(conn, 200)

    assert get_resp_header(conn, "x-robots-tag") == @header
    assert html =~ @meta
  end

  # The code-entry form is /oauth/device's 200 shape (it requires a
  # session; anonymous hits redirect to /sign-in).
  test "GET /oauth/device noindexes the code-entry form on the canonical host", %{conn: conn} do
    canonical = %{conn | host: "fluxvale.com"}
    signed = SessionHelpers.sign_in(canonical, user!())

    conn = get(signed, "/oauth/device")
    html = html_response(conn, 200)

    assert get_resp_header(conn, "x-robots-tag") == @header
    assert html =~ @meta
    assert html =~ "oauth-device-code-form"
  end
end
