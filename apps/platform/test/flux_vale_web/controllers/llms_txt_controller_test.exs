defmodule FluxValeWeb.LlmsTxtControllerTest do
  @moduledoc false

  # /llms.txt (#962): the site map AND the quickstart — the agent setup
  # prompt verbatim, then the curated links, everything generated from
  # the loaders. /llms-full.txt beside it: the complete docs corpus.

  # async: false — the body reads the docs' and blog's
  # :persistent_term sets (globals other fixtures swap) and the catalog
  # read rides the sandbox.
  use FluxValeWeb.ConnCase, async: false

  import TestSupport.DocsFixtures

  alias FluxVale.Blog
  alias FluxVale.Docs
  alias FluxVale.Docs.Loader
  alias FluxVale.Repo
  alias FluxVale.TestSupport.InstanceFixtures
  alias FluxValeWeb.AgentPrompt
  alias FluxValeWeb.Seo

  test "GET /llms.txt serves the map as text/plain", %{conn: conn} do
    conn = get(conn, ~p"/llms.txt")

    assert response(conn, 200)
    assert get_resp_header(conn, "content-type") == ["text/plain; charset=utf-8"]

    body = conn.resp_body
    assert body =~ "# FluxVale"

    assert body =~
             "> FluxVale deploys open-source apps as managed cloud instances, for the teams that self-host and for the agents that work for them."

    assert body =~ "## Set up with your agent"
  end

  test "an agent sending Accept: text/plain is not refused", %{conn: conn} do
    conn =
      conn
      |> put_req_header("accept", "text/plain")
      |> get(~p"/llms.txt")

    assert response(conn, 200)
  end

  test "the quickstart is the public setup prompt verbatim", %{conn: conn} do
    conn = get(conn, ~p"/llms.txt")
    body = conn.resp_body

    assert body =~ AgentPrompt.prompt(AgentPrompt.public_context())
    assert body =~ "You are my FluxVale setup agent."
    assert body =~ "MCP server: #{AgentPrompt.mcp_url()}"
  end

  test "every docs page is linked at its .md URL with its description", %{conn: conn} do
    conn = get(conn, ~p"/llms.txt")
    body = conn.resp_body
    origin = Seo.canonical_origin()

    for page <- Docs.all_pages() do
      line =
        "- [#{page.title}](#{origin}/docs/#{page.section}/#{page.slug}.md): #{page.description}"

      assert body =~ line
    end
  end

  test "the .md links resolve — the docs serve raw markdown there", %{conn: conn} do
    conn = get(conn, ~p"/llms.txt")
    origin = Seo.canonical_origin()

    page = Docs.get("getting-started", "first-app")
    url = "#{origin}/docs/#{page.section}/#{page.slug}.md"
    assert conn.resp_body =~ url

    path = String.replace_prefix(url, origin, "")
    markdown_conn = get(build_conn(), path)

    assert response(markdown_conn, 200)
    assert get_resp_header(markdown_conn, "content-type") == ["text/markdown; charset=utf-8"]
  end

  test "the curated links ride: pricing, policies, blog", %{conn: conn} do
    conn = get(conn, ~p"/llms.txt")
    body = conn.resp_body
    origin = Seo.canonical_origin()

    assert body =~ "## Product"

    assert body =~
             "- [Pricing](#{origin}/pricing): Prices follow the resources you choose. Estimate your monthly cost with the live calculator."

    assert body =~ "## Policies"

    assert body =~
             "- [Refund policy](#{origin}/policies/refund): FluxVale wallet balance is non-refundable and never expires"

    assert body =~
             "- [Terms of Service](#{origin}/policies/terms): The agreement between you and FluxVale"

    assert body =~
             "- [Acceptable Use Policy](#{origin}/policies/acceptable-use): What you may and may not run on FluxVale"

    assert body =~
             "- [Privacy policy](#{origin}/policies/privacy): What FluxVale collects, what it never collects, and how your data is handled"

    assert body =~ "## Blog"
    assert body =~ "- [Blog](#{origin}/blog): Updates and guides from the FluxVale team"

    # #993: the guide is a docs page now — it rides the Docs section at
    # its .md URL, and the retired address is gone from the map.
    assert body =~
             "- [Sign in with Pocket ID](#{origin}/docs/guides/sign-in-with-pocket-id.md): One passkey identity for your app suite, wired app by app"

    refute body =~ "#{origin}/guides/sign-in-with-pocket-id"

    # No "## Guides" SECTION remains. The docs group heading renders
    # "### Guides", which contains the bare string — match the exact
    # line, not the substring.
    lines = String.split(body, "\n")
    refute Enum.any?(lines, &(&1 == "## Guides"))
  end

  test "the blog's published posts are linked", %{conn: conn} do
    conn = get(conn, ~p"/llms.txt")
    body = conn.resp_body
    origin = Seo.canonical_origin()

    for post <- Blog.published() do
      assert body =~ "- [#{post.title}](#{origin}/blog/#{post.slug}): #{post.description}"
    end
  end

  test "the catalog rides: the index and each app's name and tagline", %{conn: conn} do
    version = InstanceFixtures.app_version!()
    app = Ash.load!(version, [app: :category], authorize?: false).app

    conn = get(conn, ~p"/llms.txt")
    body = conn.resp_body
    origin = Seo.canonical_origin()

    assert body =~
             "- [Catalog](#{origin}/catalog): A curated catalog of open source apps, ready to run in minutes."

    assert body =~ "- [#{app.name}](#{origin}/catalog/#{app.slug}): #{app.tagline}"
  end

  # #992: the comparison pages ride between Catalog and Docs, one line
  # per page at its .md URL — the docs lane's rule (agents get the raw
  # markdown), loader-derived so the file cannot drift from the lane.
  test "the comparisons ride: one .md line per page, between Catalog and Docs", %{conn: conn} do
    body = response(get(conn, ~p"/llms.txt"), 200)
    origin = Seo.canonical_origin()

    assert body =~ "## Comparisons"

    # The catalog slice rides a seeded DB, so its presence branches on
    # the body; Comparisons always sits before Docs.
    if body =~ "## Catalog" do
      assert at(body, "## Catalog") < at(body, "## Comparisons")
    end

    assert at(body, "## Comparisons") < at(body, "## Docs")

    assert body =~
             "- [Compare](#{origin}/compare): How FluxVale compares with other managed open-source app hosts, feature by feature, every page verified against their own pages."

    for page <- FluxVale.Compare.all_pages() do
      assert body =~ "- [#{page.title}](#{origin}/compare/#{page.slug}.md): #{page.description}"
    end
  end

  test "an empty compare tree drops the Comparisons section", %{conn: conn} do
    # The compare fixture dir starts empty (pages are written by the
    # tests that need them); the real content set is restored on exit.
    dir = TestSupport.CompareFixtures.page_dir("empty-compare-llms")
    FluxVale.Compare.Loader.load!(dir)
    on_exit(fn -> FluxVale.Compare.Loader.load!() end)

    body = response(get(conn, ~p"/llms.txt"), 200)

    refute body =~ "## Comparisons"
    # The docs ride beside it, untouched.
    assert body =~ "## Docs"
  end

  # The body length before a heading — the section's position, for the
  # order asserts above.
  defp at(body, heading) do
    body
    |> String.split(heading)
    |> hd()
    |> String.length()
  end

  test "a multi-line tagline flattens to keep the one-line link shape", %{conn: conn} do
    version = InstanceFixtures.app_version!()
    app = Ash.load!(version, [app: :category], authorize?: false).app

    # The fixture pins the tagline; the newline rides in through the
    # update action (the catalog's own edit path).
    taglined = Ash.update!(app, %{tagline: "two\nlines"}, authorize?: false)

    conn = get(conn, ~p"/llms.txt")
    body = conn.resp_body
    origin = Seo.canonical_origin()

    assert body =~ "- [#{taglined.name}](#{origin}/catalog/#{taglined.slug}): two lines"
    refute body =~ "two\nlines"
  end

  test "an empty docs tree drops the Docs and API & automation sections", %{conn: conn} do
    # The fixture root is empty (docs_fixtures' dirs hold no pages until
    # written); the real content set is restored on exit.
    dir = content_dir("empty-docs-llms")
    Loader.load!(dir)
    on_exit(fn -> Loader.load!() end)

    conn = get(conn, ~p"/llms.txt")
    body = response(conn, 200)

    refute body =~ "## Docs"
    refute body =~ "## API & automation"
    assert body =~ "## Blog"
  end

  test "the catalog section degrades when the catalog read raises; docs and blog still render", %{
    conn: conn
  } do
    # ExUnit cannot simulate a DB outage (DBConnection reconnects by
    # design), but a dropped table raises the same way — real DDL in
    # this test's sandboxed transaction, invisible to parallel lanes,
    # rolled back on exit.
    Repo.query!("DROP TABLE apps CASCADE")

    conn = get(conn, ~p"/llms.txt")
    body = response(conn, 200)

    assert body =~ "## Docs"
    assert body =~ "## Blog"
    assert body =~ "- [Pricing]"
    refute body =~ "## Catalog"
  end

  test "GET /llms-full.txt serves the corpus as text/plain", %{conn: conn} do
    conn = get(conn, ~p"/llms-full.txt")

    assert response(conn, 200)
    assert get_resp_header(conn, "content-type") == ["text/plain; charset=utf-8"]

    body = conn.resp_body
    assert body =~ "# FluxVale: the complete docs corpus"
    # A distinctive line from a real page's source, frontmatter stripped,
    # under its prepended H1.
    assert body =~ "# Create your first app"
    assert body =~ "Deploying an app on FluxVale takes a few clicks."
    # The setup prompt lives in /llms.txt, not here.
    refute body =~ "Finish setup with your agent"
    refute body =~ "MCP server:"
  end
end
