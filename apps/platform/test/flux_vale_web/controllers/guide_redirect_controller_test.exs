defmodule FluxValeWeb.GuideRedirectControllerTest do
  @moduledoc """
  The retired guide's redirect contract (#993, ADR-0044 Am. 2): the
  hand-built sign-in-with-Pocket ID guide moved into the docs
  (docs/public/guides/sign-in-with-pocket-id.md), and the old address
  keeps working with a permanent 301 to its docs page.
  """

  use FluxValeWeb.ConnCase, async: true

  test "GET /guides/sign-in-with-pocket-id 301s to its docs page", %{conn: conn} do
    conn = get(conn, ~p"/guides/sign-in-with-pocket-id")

    assert conn.status == 301
    assert get_resp_header(conn, "location") == ["/docs/guides/sign-in-with-pocket-id"]
  end
end
