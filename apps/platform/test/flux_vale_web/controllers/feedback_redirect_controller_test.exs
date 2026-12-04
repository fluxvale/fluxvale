defmodule FluxValeWeb.FeedbackRedirectControllerTest do
  @moduledoc """
  The retired board's redirect contract (#980, ADR-00055): the board
  and composer addresses 301 to GitHub Discussions, the post-page
  shape answers 410 Gone with the Discussions link in the body. The
  /feedback/new arm doubles as the route-order proof: "new" must not
  be eaten by /feedback/:slug (clauses compile in source order).
  """

  use FluxValeWeb.ConnCase, async: true

  import FluxVale.TestSupport.FeedbackFixtures

  @discussions FluxValeWeb.Discussions.url()

  test "GET /feedback 301s to GitHub Discussions", %{conn: conn} do
    conn = get(conn, ~p"/feedback")

    assert conn.status == 301
    assert get_resp_header(conn, "location") == [@discussions]
  end

  # Also the order proof: if :slug ate "new", this would 410, not 301.
  test "GET /feedback/new 301s to GitHub Discussions", %{conn: conn} do
    conn = get(conn, ~p"/feedback/new")

    assert conn.status == 301
    assert get_resp_header(conn, "location") == [@discussions]
  end

  test "GET /feedback/:slug answers 410 with the Discussions link", %{conn: conn} do
    post = post!(%{title: "Redirect gone check", description: "x"})

    conn = get(conn, ~p"/feedback/#{post.slug}")

    assert conn.status == 410
    assert get_resp_header(conn, "content-type") == ["text/html; charset=utf-8"]

    html = response(conn, 410)
    assert html =~ "This feedback board has closed."
    assert html =~ @discussions
  end

  test "GET /feedback/:bogus answers 410 with the Discussions link", %{conn: conn} do
    conn = get(conn, "/feedback/never-a-post")

    assert conn.status == 410
    assert response(conn, 410) =~ @discussions
  end
end
