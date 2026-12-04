defmodule FluxValeWeb.RoadmapController do
  @moduledoc """
  The hand-written roadmap page (#980, ADR-00055): one markdown file,
  boot-compiled by `FluxVale.Roadmap` and served as plain SSR — no
  LiveView, zero client JS, the content lanes' serving stance
  (ADR-00025 §1). The file is the source of truth; the board-status
  view this route used to render is cleanup-bound with the rest of the
  board's code.

  The route keeps its address and its `[:browser, :public_seo]` scope
  (the chrome resolution) — only the controller behind `/roadmap`
  changed. No `:og_image_path` assign: the page serves the site
  default card, allowed by the SEO audit's existing map.
  """

  use FluxValeWeb, :controller

  alias FluxVale.Roadmap

  def show(conn, _params) do
    # Dev hot reload rides here (the blog/docs pattern): without it a
    # freshly edited roadmap file missed the page until another route
    # was hit.
    Roadmap.maybe_hot_reload()
    page = Roadmap.loaded()

    conn
    |> assign(:page_title, page.title <> " · FluxVale")
    |> assign(:page_description, page.description)
    |> assign(:canonical_path, "/roadmap")
    |> assign(:page, page)
    |> render(:show)
  end
end
