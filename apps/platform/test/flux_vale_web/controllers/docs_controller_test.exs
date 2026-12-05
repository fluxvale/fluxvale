defmodule FluxValeWeb.DocsControllerTest do
  @moduledoc false

  # async: false — the docs ride :persistent_term (global state); the
  # fixtures replace it and restore the real content set on exit.

  use FluxValeWeb.ConnCase, async: false

  import TestSupport.DocsFixtures

  alias FluxVale.Docs
  alias FluxVale.Docs.Loader

  setup context do
    dir = content_dir(context.test)

    write_page!(dir, "guides", "fixture-page", page_frontmatter("fixture-page"), "The **body**.")

    write_page!(
      dir,
      "help",
      "fixture-faq",
      page_frontmatter("fixture-faq", ["faq: true"]),
      faq_fixture_body()
    )

    Loader.load!(dir)
    on_exit(fn -> Loader.load!() end)
    :ok
  end

  # The fixture FAQ page: two questions in the convention, so the
  # FAQPage assertions ride content this suite owns.
  defp faq_fixture_body do
    """
    ### First fixture question?

    First fixture answer with a [link](/docs/guides/fixture-page).

    ### Second fixture question?

    Second fixture answer.
    """
  end

  describe "GET /docs" do
    test "lists sections and pages with the docs SEO head", %{conn: conn} do
      conn = get(conn, ~p"/docs")
      html = html_response(conn, 200)

      assert html =~ "Docs · FluxVale</title>"
      assert html =~ ~s(rel="canonical" href="https://fluxvale.com/docs">)
      # The docs index card (#962).
      assert html =~ ~s(property="og:image" content="https://fluxvale.com/images/og/docs.png">)
      assert html =~ ~s(property="og:image:width" content="1200">)
      assert html =~ ~s(property="og:image:height" content="630">)

      assert html =~
               ~s(property="og:image:alt" content="Guides and answers for running your apps on FluxVale">)

      # Sections render in order, each with its page rows.
      assert html =~ "Guides"
      assert html =~ "Page fixture-page"
      assert html =~ "A test page about fixture-page."
      assert html =~ "Help"
      assert html =~ "Page fixture-faq"

      # #765: the agent handoff rides above the section map.
      assert html =~ ~s(data-testid="docs-agent-handoff")
      assert html =~ ~s(href="/docs/agents")

      # #881: the unified link-columns footer rides the docs surface
      # like every public page. Docs rides the Resources column since
      # the guide's move into the docs (#993, ADR-0044 Am. 2).
      assert html =~ ~s(data-testid="footer-docs")
      # #1010: the comparison pages link from the Resources column
      # beside Docs.
      assert html =~ ~s(data-testid="footer-compare")
      assert html =~ ~s(href="/compare")
      assert html =~ ~s(aria-label="Footer")

      # #962: the index's BreadcrumbList — Home > Docs, absolute URLs.
      assert [_match, encoded] = Regex.run(~r/id="ld-json-docs">(.*?)<\/script>/s, html)
      data = Jason.decode!(encoded)

      assert data["@context"] == "https://schema.org"
      assert data["@type"] == "BreadcrumbList"

      assert [
               %{"position" => 1, "name" => "Home", "item" => "https://fluxvale.com/"},
               %{"position" => 2, "name" => "Docs", "item" => "https://fluxvale.com/docs"}
             ] = data["itemListElement"]
    end
  end

  describe "GET /docs/:section" do
    test "lists the section's pages with the sectioned sidebar", %{conn: conn} do
      conn = get(conn, ~p"/docs/guides")
      html = html_response(conn, 200)

      assert html =~ "Guides · FluxVale Docs</title>"
      assert html =~ ~s(rel="canonical" href="https://fluxvale.com/docs/guides">)
      # The section's card (#962) — Guides', not the index's.
      assert html =~
               ~s(property="og:image" content="https://fluxvale.com/images/og/docs-guides.png">)

      assert html =~ ~s(property="og:image:width" content="1200">)
      assert html =~ ~s(property="og:image:height" content="630">)

      assert html =~
               ~s(property="og:image:alt" content="How the platform works, feature by feature.">)

      assert html =~ "Page fixture-page"
      # The section lists only its own pages (the sidebar carries the
      # other sections' page titles, so the DESCRIPTION is the
      # content-side tell here).
      refute html =~ "A test page about fixture-faq."

      # The sidebar (ADR-0044 §5): every section present. A section
      # listing marks nothing current — only an article page carries
      # the active mark.
      assert html =~ ~s(aria-label="Documentation")
      assert html =~ ~s(href="/docs/guides/fixture-page")
      assert html =~ ~s(href="/docs/help/fixture-faq")

      # #799: the agent guide is the sidebar's first top-level entry,
      # above the content-derived sections (the index page's placement).
      document = LazyHTML.from_document(html)
      nav_links = LazyHTML.query(document, "nav.docs-nav a")
      nav_hrefs = LazyHTML.attribute(nav_links, "href")

      assert List.first(nav_hrefs) == "/docs/agents"
      assert "/docs/guides" in nav_hrefs

      refute html =~ ~s(aria-current="page")

      # #962: the section's BreadcrumbList — Home > Docs > Guides.
      assert [_match, encoded] = Regex.run(~r/id="ld-json-docs">(.*?)<\/script>/s, html)
      data = Jason.decode!(encoded)

      assert [
               %{"position" => 1, "name" => "Home", "item" => "https://fluxvale.com/"},
               %{"position" => 2, "name" => "Docs", "item" => "https://fluxvale.com/docs"},
               %{
                 "position" => 3,
                 "name" => "Guides",
                 "item" => "https://fluxvale.com/docs/guides"
               }
             ] = data["itemListElement"]
    end

    test "an unknown section is a real 404", %{conn: conn} do
      conn = get(conn, ~p"/docs/no-such-section")

      assert response(conn, 404)
    end
  end

  describe "GET /docs/:section/:slug" do
    test "renders the page with sidebar nav and rendered markdown", %{conn: conn} do
      conn = get(conn, ~p"/docs/guides/fixture-page")
      html = html_response(conn, 200)

      assert html =~ "Page fixture-page · FluxVale Docs</title>"
      assert html =~ ~s(rel="canonical" href="https://fluxvale.com/docs/guides/fixture-page">)
      assert html =~ ~s(name="description" content="A test page about fixture-page.")
      # A page shares its section's card (#962), with the page's own
      # description as the alt.
      assert html =~
               ~s(property="og:image" content="https://fluxvale.com/images/og/docs-guides.png">)

      assert html =~ ~s(property="og:image:width" content="1200">)
      assert html =~ ~s(property="og:image:height" content="630">)
      assert html =~ ~s(property="og:image:alt" content="A test page about fixture-page.")

      # The breadcrumb names the section, the sidebar marks the page.
      assert html =~ ~s(href="/docs/guides">Guides)
      assert html =~ ~s(aria-label="Documentation")
      assert html =~ ~s(aria-current="page")

      # #799: the agent guide rides every docs sidebar; the article's
      # own link is the active one, not the agent entry.
      document = LazyHTML.from_document(html)
      agent_entry = LazyHTML.query(document, ~s(nav.docs-nav a[href="/docs/agents"]))
      agent_text = LazyHTML.text(agent_entry)
      entry_html = LazyHTML.to_html(agent_entry)

      assert String.trim(agent_text) == "Set up with your agent"
      refute entry_html =~ ~s(aria-current)
      refute entry_html =~ "docs-nav-link-active"

      # The body is rendered markdown, not raw source.
      assert html =~ "The <strong>body</strong>."

      # #962: the page's BreadcrumbList — Home > Docs > Guides > this
      # page, the page's own title as the last item's name.
      assert [_match, encoded] = Regex.run(~r/id="ld-json-docs">(.*?)<\/script>/s, html)
      data = Jason.decode!(encoded)

      assert [
               %{"position" => 1, "name" => "Home", "item" => "https://fluxvale.com/"},
               %{"position" => 2, "name" => "Docs", "item" => "https://fluxvale.com/docs"},
               %{
                 "position" => 3,
                 "name" => "Guides",
                 "item" => "https://fluxvale.com/docs/guides"
               },
               %{
                 "position" => 4,
                 "name" => "Page fixture-page",
                 "item" => "https://fluxvale.com/docs/guides/fixture-page"
               }
             ] = data["itemListElement"]
    end

    test "a known section with an unknown slug is a real 404", %{conn: conn} do
      conn = get(conn, ~p"/docs/guides/no-such-page")

      assert response(conn, 404)
    end

    test "the faq page's FAQPage block decodes to its questions with plain-text answers",
         %{conn: conn} do
      conn = get(conn, ~p"/docs/help/fixture-faq")
      html = html_response(conn, 200)

      assert [_match, encoded] = Regex.run(~r/id="ld-json-docs-faq">(.*?)<\/script>/s, html)
      data = Jason.decode!(encoded)

      assert data["@context"] == "https://schema.org"
      assert data["@type"] == "FAQPage"

      assert [
               %{
                 "@type" => "Question",
                 "name" => "First fixture question?",
                 "acceptedAnswer" => %{"@type" => "Answer", "text" => first}
               },
               %{
                 "@type" => "Question",
                 "name" => "Second fixture question?",
                 "acceptedAnswer" => %{"@type" => "Answer", "text" => second}
               }
             ] = data["mainEntity"]

      assert first == "First fixture answer with a link."
      assert second == "Second fixture answer."
    end

    test "a docs page without faq items carries no FAQPage block", %{conn: conn} do
      conn = get(conn, ~p"/docs/guides/fixture-page")
      html = html_response(conn, 200)

      refute html =~ "ld-json-docs-faq"
    end

    test "the served faq page exposes its nine rendered questions", %{conn: conn} do
      # The real content set, not the fixtures: nine questions is the
      # page's own contract.
      Loader.load!()

      conn = get(conn, ~p"/docs/help/faq")
      html = html_response(conn, 200)

      assert [_match, encoded] = Regex.run(~r/id="ld-json-docs-faq">(.*?)<\/script>/s, html)
      %{"@type" => "FAQPage", "mainEntity" => questions} = Jason.decode!(encoded)

      assert length(questions) == 9

      for %{"name" => name, "acceptedAnswer" => %{"text" => text}} <- questions do
        assert String.ends_with?(name, "?")
        assert text != ""
        # Plain text: no HTML reaches the JSON-LD answer.
        refute text =~ "<"
      end
    end
  end

  describe "GET /docs/:section/:slug.md" do
    test "serves the page-shaped markdown, frontmatter stripped (#962)", %{conn: conn} do
      conn = get(conn, ~p"/docs/guides/fixture-page.md")

      assert response(conn, 200)
      assert get_resp_header(conn, "content-type") == ["text/markdown; charset=utf-8"]

      # Page-shaped: frontmatter gone, title + description on top — the
      # same shaper /llms-full.txt uses (Docs.markdown/1), no HTML render.
      page = Docs.get("guides", "fixture-page")
      assert conn.resp_body == Docs.markdown(page)
      refute conn.resp_body =~ "title: Page fixture-page"
      assert conn.resp_body =~ "# Page fixture-page"
      assert conn.resp_body =~ "A test page about fixture-page."
      assert conn.resp_body =~ "The **body**."
      refute conn.resp_body =~ "<strong>"
    end

    test "an unknown .md slug is a real 404 like the HTML arm", %{conn: conn} do
      conn = get(conn, ~p"/docs/guides/no-such-page.md")

      assert response(conn, 404)
    end
  end

  # #993: the hand-built guide moved into the docs, and the
  # load-bearing content assertions moved with it — now against the
  # served docs page. The real content set loads over the fixtures
  # (the faq test's pattern), and flat strips tags before collapsing
  # whitespace: asserted spans cross rendered tags here (the callback
  # table's cells are code spans).
  describe "GET /docs/guides/sign-in-with-pocket-id" do
    test "renders the moved guide with the docs-page SEO shape", %{conn: conn} do
      Loader.load!()

      conn = get(conn, ~p"/docs/guides/sign-in-with-pocket-id")
      html = html_response(conn, 200)

      assert html =~ "Sign in with Pocket ID · FluxVale Docs</title>"

      assert html =~
               ~s(rel="canonical" href="https://fluxvale.com/docs/guides/sign-in-with-pocket-id">)

      # A page shares its section's card (#962): the Guides card.
      assert html =~
               ~s(property="og:image" content="https://fluxvale.com/images/og/docs-guides.png">)

      # The "linked both ways" half: the lead links the concept page.
      assert html =~ ~s(href="/docs/guides/sso")
    end

    test "walks the wiring for anonymous visitors", %{conn: conn} do
      Loader.load!()

      conn = get(conn, ~p"/docs/guides/sign-in-with-pocket-id")
      html = html_response(conn, 200)
      flat = flatten(html)

      assert html =~ "What this gives you"

      # Deploy order: the env-configured apps need the client first.
      # ActualBudget wires after its first open, so its order is
      # loose.
      assert html =~ "Deploy Pocket ID first"
      assert flat =~ "Vaultwarden and Vikunja read their provider settings"
      assert flat =~ "redeploying it with the values"
      assert flat =~ "ActualBudget wires after its first open"
    end

    test "carries the six apps and their pinned callback paths", %{conn: conn} do
      Loader.load!()

      conn = get(conn, ~p"/docs/guides/sign-in-with-pocket-id")
      html = html_response(conn, 200)
      flat = flatten(html)

      for app <- ["Forgejo", "Kavita", "Vaultwarden", "ActualBudget", "Memos", "Vikunja"] do
        assert html =~ app
      end

      # The same values the catalog seed pins (catalog_seed_test's
      # #511 test) — a doc that drifts from the data is a lie.
      for path <- [
            "/user/oauth2/PocketID/callback",
            "/signin-oidc",
            "/identity/connect/oidc-signin",
            "/openid/callback",
            "/auth/callback",
            "/auth/openid/pocketid"
          ] do
        assert flat =~ path
      end
    end

    test "states the honest weights", %{conn: conn} do
      Loader.load!()

      conn = get(conn, ~p"/docs/guides/sign-in-with-pocket-id")
      html = html_response(conn, 200)
      flat = flatten(html)

      # Always-on is not a plan tier.
      assert html =~ "Keep Pocket ID awake"
      assert flat =~ "Run the identity instance always-on"
      # The sleeping failure mode, named plainly, with its blast radius.
      assert flat =~ "error with a retry hint"
      assert flat =~ "every app that points at it fails with them"
      # Destroy means identity loss, with the recovery materials named.
      assert flat =~ "The identities it holds are lost with it"
      # The recovery materials, named: backup password + encryption key.
      assert flat =~ "the backup password and"
      assert flat =~ "the encryption key you chose at deploy"
      # The issuer has to work from app containers, not only the
      # browser.
      assert flat =~ "from the app's container"
    end

    test "states the automatic-way scope", %{conn: conn} do
      Loader.load!()

      conn = get(conn, ~p"/docs/guides/sign-in-with-pocket-id")
      html = html_response(conn, 200)
      flat = flatten(html)

      assert html =~ "The automatic way"
      assert flat =~ "Sign in with your Pocket ID"
      assert html =~ "Settings → API keys"
      # The scope names all three covered apps (ActualBudget joined
      # the recipes).
      assert flat =~ "The automatic path currently covers Vaultwarden, Vikunja, and ActualBudget"
      # The deploy-form tick is scoped to the deploy-form apps, and
      # the card names ActualBudget's wire-after-first-open lane —
      # the wiring refuses pre-deploy until the app is claimed, so
      # no sentence may promise it the tick.
      assert flat =~ "on the configuration step for Vaultwarden and Vikunja"
      assert flat =~ "ActualBudget wires after its first open instead"
      # Five per-app sections stay manual, ActualBudget's walks the
      # automatic flow (there is no manual path for it on this
      # packaging).
      assert flat =~ "The per-app sections below cover all six"
      # The real card label on the Pocket ID instance page.
      assert flat =~ "Sign-in with Pocket ID"
      # The manual path stays.
      assert html =~ "Wire Vaultwarden"
    end

    test "carries the honest per-app notes", %{conn: conn} do
      Loader.load!()

      conn = get(conn, ~p"/docs/guides/sign-in-with-pocket-id")
      html = html_response(conn, 200)
      flat = flatten(html)

      # Forgejo: the auth source name is part of the callback path.
      assert flat =~ "Name it PocketID, because the name is part of the callback path"
      # Kavita: the optional logout callback, and PKCE on (the
      # ASP.NET default its client rides).
      assert flat =~ "/signout-callback-oidc as the client's logout callback"
      assert flat =~ "For the Kavita client in Pocket ID, turn on PKCE"
      # Vaultwarden: master password + the second-passkey circularity,
      # and PKCE stated without contradiction (the client side is the
      # opt-in, Vaultwarden's own default matches it).
      assert flat =~ "The master password still unlocks the vault"
      assert flat =~ "second passkey for Pocket ID somewhere outside Vaultwarden"
      assert flat =~ "Vaultwarden uses PKCE by default"
      refute flat =~ "PKCE is on by default on both ends"
      # ActualBudget: the first open and its server password claim
      # the instance, the wiring refuses before that, and the first
      # Pocket ID sign-in creates the admin account. The stale
      # deploy-form discovery-URL claim (the catalog refuses the key
      # since #521) stays gone.
      assert flat =~ "Open ActualBudget once and set its server password"
      assert flat =~ "That first open claims the instance"
      assert flat =~ "the first Pocket ID sign-in creates an admin account"
      refute flat =~ "Set the discovery URL"
      # Memos: keep one admin password as the recovery path.
      assert flat =~ "Keep one admin password login as your recovery path"
      # PKCE per client: on for Vaultwarden, Kavita, and ActualBudget,
      # off for Vikunja (its client sends no challenge).
      assert flat =~ "Turn PKCE on for the Vaultwarden, Kavita, and ActualBudget clients"
      assert flat =~ "Leave it off for the Vikunja client"
      assert flat =~ "public URL with no trailing slash. It must match exactly"
      assert flat =~ "whatever the display name says"
      # The suite-wide posture: one local way in, platform sign-in
      # independent.
      assert flat =~ "Keep one local way in per app"
      assert flat =~ "never depends on Pocket ID"
    end
  end

  defp flatten(html) do
    html
    |> String.replace(~r/<[^>]+>/, "")
    |> String.replace(~r/\s+/, " ")
  end
end
