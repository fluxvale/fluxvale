defmodule FluxValeWeb.SitemapController do
  @moduledoc """
  /sitemap.xml (#164, ADR-00025 §3+4): the prod-origin URL set — home,
  the catalog index, the roadmap (#980, lastmod = the content file's
  `last_updated` frontmatter), the blog index, one URL per catalog app
  with its updated_at lastmod, one URL per published blog post
  (lastmod = the post's date), and the public docs (#962): the index,
  /docs/agents, one URL per section, one per page — bare locs, no
  lastmod (ADR-0044's deferred follow-up: evergreen pages have no
  honest lastmod, so the static slice's shape settles the semantics).
  The comparison pages (#992) ride one URL per page with `<lastmod>` =
  the page's `verified` date.
  The board's URLs left with the board (#980: retired, redirects
  answer the addresses). The document itself is built by
  `FluxValeWeb.SitemapXML` (why not HEEx: see that module — LiveView's
  root-tag attribute injection breaks XML well-formedness).
  """

  use FluxValeWeb, :controller

  alias FluxVale.Blog
  alias FluxVale.Catalog.App
  alias FluxVale.Compare
  alias FluxVale.Docs
  alias FluxVale.Roadmap
  alias FluxValeWeb.SitemapXML

  def show(conn, _params) do
    # Dev hot reload rides here too (CodeRabbit + hostile review #326):
    # without it a freshly authored post showed on /blog and the feed
    # but not on the sitemap until another blog route was hit.
    Blog.maybe_hot_reload()
    # Same pattern for the docs tree (#962): without it a freshly
    # authored docs page missed the sitemap until another docs route
    # was hit.
    Docs.maybe_hot_reload()
    # And for the roadmap file (#980): a freshly edited page's new
    # last_updated missed the sitemap the same way.
    Roadmap.maybe_hot_reload()
    # And for the compare tree (#992): a freshly authored page missed
    # the sitemap the same way.
    Compare.maybe_hot_reload()

    apps =
      App
      |> Ash.Query.for_read(:read, %{}, actor: nil)
      |> Ash.Query.sort(:slug)
      |> Ash.read!()

    conn
    |> put_resp_content_type("application/xml")
    |> send_resp(
      200,
      SitemapXML.build(
        apps,
        Blog.published(),
        Docs.sections_with_pages(),
        Roadmap.last_updated(),
        Compare.all_pages()
      )
    )
  end
end
