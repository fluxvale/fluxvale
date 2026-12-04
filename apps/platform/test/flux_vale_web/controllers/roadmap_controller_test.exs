defmodule FluxValeWeb.RoadmapControllerTest do
  @moduledoc """
  The hand-written roadmap page (#980, ADR-00055): 200 anonymously,
  the SEO assigns ride the frontmatter, and the three headings render
  from the content file — not from board statuses.
  """

  use FluxValeWeb.ConnCase, async: true

  alias FluxVale.Roadmap

  test "GET /roadmap renders the content file's headings", %{conn: conn} do
    conn = get(conn, ~p"/roadmap")
    html = html_response(conn, 200)

    assert conn.status == 200
    assert html =~ "Shipping next"
    assert html =~ "Exploring"
    assert html =~ "Recently shipped"
  end

  test "the SEO assigns ride the frontmatter and the canonical path", %{conn: conn} do
    page = Roadmap.loaded()

    conn = get(conn, ~p"/roadmap")
    html = html_response(conn, 200)

    assert html =~ "Roadmap · FluxVale</title>"
    assert html =~ ~s(name="description" content="#{page.description}")
    assert html =~ ~s(rel="canonical" href="https://fluxvale.com/roadmap")
  end
end
