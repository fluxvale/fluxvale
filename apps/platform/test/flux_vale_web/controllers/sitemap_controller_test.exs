defmodule FluxValeWeb.SitemapControllerTest do
  @moduledoc false

  # async: false — the urlset now includes the blog's persistent_term
  # posts (global state); blog fixtures replace them and restore on exit.

  use FluxValeWeb.ConnCase, async: false

  import Record, only: [defrecord: 2]

  alias FluxVale.Blog.Loader
  alias FluxVale.Docs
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

  # #511: the sign-in-with-Pocket ID guide joins the static slice —
  # the #396 pricing shape, a published page beside the policies.
  test "the sign-in-with-Pocket ID guide is a static URL (#511)", %{conn: conn} do
    conn = get(conn, ~p"/sitemap.xml")
    xml = response(conn, 200)

    assert xml =~ "<loc>https://fluxvale.com/guides/sign-in-with-pocket-id</loc>"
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

  # #412 T4: the board index is a static URL and every post rides with
  # its updated_at lastmod — declined and duplicate included (public
  # pages all, ADR-0026 §4).
  test "the feedback board and every post are listed with lastmod", %{conn: conn} do
    open = FeedbackFixtures.post!(%{title: "Sitemap open request", description: "x"})
    declined = FeedbackFixtures.post!(%{title: "Sitemap declined request", description: "x"})
    FeedbackFixtures.move_status!(declined, :declined)
    original = FeedbackFixtures.post!(%{title: "Sitemap original request", description: "x"})
    dup = FeedbackFixtures.post!(%{title: "Sitemap duplicate request", description: "x"})
    FeedbackFixtures.move_status!(dup, :duplicate, duplicate_of: original)

    xml = response(get(conn, ~p"/sitemap.xml"), 200)

    assert xml =~ "<loc>https://fluxvale.com/feedback</loc>"

    for post <- [open, declined, dup] do
      lastmod =
        post.updated_at
        |> DateTime.to_date()
        |> Date.to_iso8601()

      assert xml =~
               "<loc>https://fluxvale.com/feedback/#{post.slug}</loc><lastmod>#{lastmod}</lastmod>"
    end

    # Well-formedness still holds with the feedback rows in the set.
    charlist = String.to_charlist(xml)
    assert {_doc, []} = :xmerl_scan.string(charlist)
  end

  # #412 T9: the roadmap joins the static slice with a lastmod — the
  # latest status_changed_at across posts (the last status move is what
  # last reshaped the board).
  test "the roadmap is listed with the latest status-change lastmod", %{conn: conn} do
    started = FeedbackFixtures.post!(%{title: "Sitemap roadmap started", description: "x"})
    FeedbackFixtures.move_status!(started, :started)
    FeedbackFixtures.set_status_changed_at!(started, hours_ago(48))

    to_complete = FeedbackFixtures.post!(%{title: "Sitemap roadmap completed", description: "x"})
    shipped = FeedbackFixtures.move_status!(to_complete, :completed)

    lastmod =
      shipped.status_changed_at
      |> DateTime.to_date()
      |> Date.to_iso8601()

    xml = response(get(conn, ~p"/sitemap.xml"), 200)

    assert xml =~ "<loc>https://fluxvale.com/roadmap</loc><lastmod>#{lastmod}</lastmod>"
  end

  test "the roadmap lists without a lastmod when no post has moved", %{conn: conn} do
    FeedbackFixtures.post!(%{title: "Sitemap roadmap never moved", description: "x"})

    xml = response(get(conn, ~p"/sitemap.xml"), 200)

    assert xml =~ "<loc>https://fluxvale.com/roadmap</loc></url>"
    refute xml =~ "roadmap</loc><lastmod>"
  end

  # #962: the whole-surface contract — the served urlset equals the
  # expected set exactly, both directions. The static list is
  # duplicated deliberately: the duplication IS the drift check — a
  # route added on one side only (router/sitemap vs this test) fails
  # the set equality. Docs URLs derive from the docs seam and the
  # app/blog/feedback URLs from the fixture rows, mirroring exactly
  # what the controller passes the builder.
  test "the served urlset equals the expected set: statics, docs, and the fixture rows", %{
    conn: conn
  } do
    version = InstanceFixtures.app_version!()
    app = Ash.load!(version, [app: :category], authorize?: false).app
    feedback = FeedbackFixtures.post!(%{title: "Sitemap expected set", description: "x"})
    origin = "https://fluxvale.com"

    static_paths = [
      "/",
      "/catalog",
      "/pricing",
      "/feedback",
      "/blog",
      "/roadmap",
      "/policies/refund",
      "/policies/terms",
      "/policies/acceptable-use",
      "/policies/privacy",
      "/guides/sign-in-with-pocket-id"
    ]

    docs_paths =
      ["/docs", "/docs/agents"] ++
        Enum.flat_map(Docs.sections_with_pages(), fn {section, pages} ->
          ["/docs/#{section.key}" | Enum.map(pages, &"/docs/#{section.key}/#{&1.slug}")]
        end)

    fixture_paths = [
      "/catalog/#{app.slug}",
      # The setup's published fixture post; the draft must not serve.
      "/blog/sitemap-post",
      "/feedback/#{feedback.slug}"
    ]

    paths = static_paths ++ docs_paths ++ fixture_paths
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

  defp hours_ago(hours), do: DateTime.add(DateTime.utc_now(), -hours * 3_600, :second)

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
