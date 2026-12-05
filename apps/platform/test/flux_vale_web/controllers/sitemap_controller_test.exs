defmodule FluxValeWeb.SitemapControllerTest do
  @moduledoc false

  # async: false — the urlset now includes the blog's persistent_term
  # posts (global state); blog fixtures replace them and restore on exit.

  use FluxValeWeb.ConnCase, async: false

  import Record, only: [defrecord: 2]

  alias FluxVale.Blog.Loader
  alias FluxVale.Docs
  alias FluxVale.Roadmap
  alias FluxVale.TestSupport.FeedbackFixtures
  alias FluxVale.TestSupport.InstanceFixtures
  alias TestSupport.BlogFixtures

  defrecord :xml_text, Record.extract(:xmlText, from_lib: "xmerl/include/xmerl.hrl")

  setup context do
    dir = BlogFixtures.post_dir(context.test)
    post = BlogFixtures.post_frontmatter("sitemap-post")
    BlogFixtures.write_post!(dir, "sitemap-post", post)

    draft = BlogFixtures.post_frontmatter("sitemap-draft", ["draft: true"])
    BlogFixtures.write_post!(dir, "sitemap-draft", draft)

    Loader.load!(dir)
    on_exit(fn -> Loader.load!() end)
    :ok
  end

  test "the urlset lists home, the catalog, and every app at the prod origin", %{conn: conn} do
    version = InstanceFixtures.app_version!()
    app = Ash.load!(version, [app: :category], authorize?: false).app

    conn = get(conn, ~p"/sitemap.xml")
    xml = response(conn, 200)
    content_type = get_resp_header(conn, "content-type")

    lastmod =
      app.updated_at
      |> DateTime.to_date()
      |> Date.to_iso8601()

    assert conn.status == 200
    assert List.first(content_type) =~ "application/xml"
    # The declaration must land verbatim — an escaped &lt;?xml prolog is
    # character data before the root element and strict parsers reject it.
    assert String.starts_with?(xml, ~s(<?xml version="1.0" encoding="UTF-8"?>))
    # Well-formed, not just substring-plausible: a real parse (xmerl) and
    # no root-tag attribute injection (phx-r is valueless — invalid XML).
    parsed =
      xml
      |> String.to_charlist()
      |> :xmerl_scan.string()

    assert {_doc, []} = parsed
    refute xml =~ "phx-r"
    assert xml =~ "<loc>https://fluxvale.com/</loc>"
    assert xml =~ "<loc>https://fluxvale.com/catalog</loc>"
    assert xml =~ "<loc>https://fluxvale.com/catalog/#{app.slug}</loc>"
    assert xml =~ "<lastmod>#{lastmod}</lastmod>"
  end

  test "an empty catalog still lists the static URLs", %{conn: conn} do
    conn = get(conn, ~p"/sitemap.xml")
    xml = response(conn, 200)

    assert conn.status == 200
    assert xml =~ "<loc>https://fluxvale.com/</loc>"
    assert xml =~ "<loc>https://fluxvale.com/catalog</loc>"
    refute xml =~ "/catalog/app-"
  end

  test "the published policy pages are static URLs (#140, #365, fv332 D5)", %{conn: conn} do
    conn = get(conn, ~p"/sitemap.xml")
    xml = response(conn, 200)

    assert xml =~ "<loc>https://fluxvale.com/policies/refund</loc>"
    assert xml =~ "<loc>https://fluxvale.com/policies/terms</loc>"
    assert xml =~ "<loc>https://fluxvale.com/policies/acceptable-use</loc>"
    assert xml =~ "<loc>https://fluxvale.com/policies/privacy</loc>"
  end

  # #993: the guide's docs page rides the docs slice — a section page
  # in sidebar order, bare loc like every docs URL. The old address is
  # gone from the sitemap: it answers a redirect now, and redirects do
  # not ride the sitemap.
  test "the sign-in-with-Pocket ID docs page is listed, the old address is not", %{conn: conn} do
    conn = get(conn, ~p"/sitemap.xml")
    xml = response(conn, 200)

    assert xml =~ "<loc>https://fluxvale.com/docs/guides/sign-in-with-pocket-id</loc>"
    # The leading <loc> + full-origin prefix keeps the refute safe: the
    # docs URL shares the /guides/sign-in-with-pocket-id tail.
    refute xml =~ "<loc>https://fluxvale.com/guides/"
  end

  # #396: the published pricing rides the static slice beside the
  # catalog — public, canonical, no lastmod.
  test "the pricing page is a static URL (#396)", %{conn: conn} do
    conn = get(conn, ~p"/sitemap.xml")
    xml = response(conn, 200)

    assert xml =~ "<loc>https://fluxvale.com/pricing</loc>"
  end

  test "the blog index is static and posts carry their dates (ADR-00025 §1)", %{conn: conn} do
    conn = get(conn, ~p"/sitemap.xml")
    xml = response(conn, 200)

    assert xml =~ "<loc>https://fluxvale.com/blog</loc>"
    assert xml =~ "<loc>https://fluxvale.com/blog/sitemap-post</loc>"

    assert xml =~
             ~s(<loc>https://fluxvale.com/blog/sitemap-post</loc><lastmod>2026-10-31</lastmod>)

    # Drafts never ride the sitemap (ADR-00025: excluded everywhere).
    refute xml =~ "sitemap-draft"
  end

  # #980: the board is retired — no board URL rides the sitemap (the
  # addresses answer redirects now). A seeded post proves the post
  # rows cannot leak in either: the builder no longer reads the table.
  test "no board URL is listed, not even with a post in the table", %{conn: conn} do
    FeedbackFixtures.post!(%{title: "Sitemap unlisted post", description: "x"})

    xml = response(get(conn, ~p"/sitemap.xml"), 200)

    refute xml =~ "/feedback"
  end

  # #980: the roadmap's lastmod is the content file's `last_updated`
  # frontmatter — the date an edit declares, no board state behind it.
  test "the roadmap is listed with the frontmatter's last_updated", %{conn: conn} do
    lastmod = Date.to_iso8601(Roadmap.last_updated())

    xml = response(get(conn, ~p"/sitemap.xml"), 200)

    assert xml =~ "<loc>https://fluxvale.com/roadmap</loc><lastmod>#{lastmod}</lastmod>"
  end

  # #992: the comparison index joins the static slice and every page
  # carries its `verified` date as the lastmod — an honest lastmod,
  # the roadmap's precedent.
  test "the compare index is static and pages carry their verified lastmod (#992)", %{
    conn: conn
  } do
    xml = response(get(conn, ~p"/sitemap.xml"), 200)

    assert xml =~ "<loc>https://fluxvale.com/compare</loc>"

    for page <- FluxVale.Compare.all_pages() do
      lastmod = Date.to_iso8601(page.verified)

      assert xml =~
               "<loc>https://fluxvale.com/compare/#{page.slug}</loc><lastmod>#{lastmod}</lastmod>"
    end
  end

  # #962: the whole-surface contract — the served urlset equals the
  # expected set exactly, both directions. The static list is
  # duplicated deliberately: the duplication IS the drift check — a
  # route added on one side only (router/sitemap vs this test) fails
  # the set equality. Docs URLs derive from the docs seam and the
  # app/blog URLs from the fixture rows, mirroring exactly what the
  # controller passes the builder.
  test "the served urlset equals the expected set: statics, docs, and the fixture rows", %{
    conn: conn
  } do
    version = InstanceFixtures.app_version!()
    app = Ash.load!(version, [app: :category], authorize?: false).app
    origin = "https://fluxvale.com"

    static_paths = [
      "/",
      "/catalog",
      "/compare",
      "/pricing",
      "/blog",
      "/roadmap",
      "/policies/refund",
      "/policies/terms",
      "/policies/acceptable-use",
      "/policies/privacy"
    ]

    docs_paths =
      ["/docs", "/docs/agents"] ++
        Enum.flat_map(Docs.sections_with_pages(), fn {section, pages} ->
          ["/docs/#{section.key}" | Enum.map(pages, &"/docs/#{section.key}/#{&1.slug}")]
        end)

    # #992: one URL per comparison page, loader-derived like the docs
    # rows above.
    compare_paths =
      Enum.map(FluxVale.Compare.all_pages(), &"/compare/#{&1.slug}")

    fixture_paths = [
      "/catalog/#{app.slug}",
      # The setup's published fixture post; the draft must not serve.
      "/blog/sitemap-post"
    ]

    paths = static_paths ++ docs_paths ++ compare_paths ++ fixture_paths
    urls = Enum.map(paths, &(origin <> &1))
    expected = MapSet.new(urls)

    xml = response(get(conn, ~p"/sitemap.xml"), 200)
    served = served_locs(xml)

    missing = MapSet.difference(expected, served)
    stale = MapSet.difference(served, expected)

    assert MapSet.size(missing) == 0,
           "URLs missing from the sitemap: #{inspect(MapSet.to_list(missing))}"

    assert MapSet.size(stale) == 0,
           "stale URLs in the sitemap: #{inspect(MapSet.to_list(stale))}"
  end

  # The served XML's <loc> set (xmerl — the same well-formedness the
  # other tests pin), as a set for the equality assert.
  defp served_locs(xml) do
    parsed =
      xml
      |> String.to_charlist()
      |> :xmerl_scan.string()

    {doc, []} = parsed
    nodes = :xmerl_xpath.string(~c'//url/loc/text()', doc)

    locs =
      Enum.map(nodes, fn node ->
        value = xml_text(node, :value)
        List.to_string(value)
      end)

    MapSet.new(locs)
  end
end
