defmodule FluxValeWeb.PageControllerTest do
  use FluxValeWeb.ConnCase, async: true

  alias FluxVale.Identity.User
  alias FluxVale.Pricing
  alias FluxVale.Pricing.Size
  alias FluxVale.TestSupport.AccountsFixtures
  alias FluxVale.TestSupport.ApiPat
  alias FluxVale.TestSupport.InstanceFixtures
  alias FluxVale.TestSupport.PricingFixtures
  alias FluxVale.TestSupport.SessionHelpers

  # The root layout's <title> suffix is " · Phoenix Framework" — boilerplate
  # this PR doesn't own — so the scaffold regression guard asserts on the
  # rendered <body> rather than the whole document.
  defp landing_body(html) do
    html
    |> String.split("<body>")
    |> List.last()
  end

  test "GET / renders the landing page", %{conn: conn} do
    conn = get(conn, ~p"/")
    html = html_response(conn, 200)
    body = landing_body(html)

    assert html =~ ~r/<h1[^>]*>\s*Open source apps, running in minutes\./
    assert html =~ "FluxVale, deploy open source apps from the dashboard or an agent"
    assert html =~ ~s(href="/catalog")
    assert html =~ ~s(href="/sign-in")
    assert html =~ ~s(href="/docs/agents")
    # The sign-in redirect target is this page — its flash must render here.
    assert html =~ ~s(id="flash-group")

    assert body =~ ~r/>\s*Docs\s*<\/a>/
    assert body =~ ">Apps</a>"
    assert body =~ ~r/>Sign in/
    assert body =~ "How it works"
    assert body =~ "Two ways to a running app"
    assert body =~ "From the dashboard"
    assert body =~ "Pick an app"
    assert body =~ "Deploy"
    assert body =~ "FluxVale runs it"
    assert body =~ "From your agent"
    assert body =~ "Ask for the app"
    assert body =~ "The agent deploys"
    assert body =~ "Ways in"
    assert body =~ "Dashboard"
    assert body =~ "MCP server"
    assert body =~ "https://mcp.fluxvale.com/mcp"
    assert body =~ "Terraform provider"
    assert body =~ "FluxVale CLI"
    assert body =~ "Get started"
    assert body =~ "Have an agent? Set it up"
    assert body =~ "Browse the catalog"
    assert body =~ "Simple pricing"
    assert body =~ "a welcome credit"
    # The pricing capsule and the hero sub carry the lane's two biggest
    # claims — pinned in full like the rest of the surface's copy (#882).
    assert body =~ "Every app runs on infrastructure we manage for you"
    assert body =~ "Updates, TLS, backups, and monitoring are included."

    assert body =~
             "Or hand it to your agent from Claude Code, Cursor, VS Code, or any MCP client."

    assert body =~ "© #{Date.utc_today().year} FluxVale"

    # Phoenix scaffold regression guard — the old page must stay gone.
    refute body =~ "Phoenix Framework"
    refute body =~ "Peace of mind from prototype to production"

    assert conn.assigns[:page_title] =~ "deploy open source apps from the dashboard or an agent"

    assert conn.assigns[:page_description] =~
             "Pick an open source app from the catalog and deploy it in minutes. Or hand it to your agent from Claude Code, Cursor, VS Code, or any MCP client. FluxVale keeps it running."
  end

  # #797: the navbar's Docs label is the docs root — the docs index
  # leads with the agent handoff, so setup stays one row away.
  test "GET / navbar Docs link points at the docs root (#797)", %{conn: conn} do
    html = html_response(get(conn, ~p"/"), 200)

    links =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("nav[aria-label='Primary'] a")

    link =
      Enum.find(links, fn link ->
        text = LazyHTML.text(link)
        String.trim(text) == "Docs"
      end)

    assert %LazyHTML{} = link
    assert LazyHTML.attribute(link, "href") == ["/docs"]
  end

  # fv332 D5: the landing's own footer (foot-links, distinct from the
  # chrome footer) carries the legal set — privacy lands beside terms
  # and acceptable use.
  test "GET / footer links the legal pages including privacy", %{conn: conn} do
    conn = get(conn, ~p"/")
    html = html_response(conn, 200)

    assert html =~ ~s(data-testid="footer-terms")
    assert html =~ ~s(data-testid="footer-acceptable-use")
    assert html =~ ~s(data-testid="footer-privacy")
    assert html =~ ~s(href="/policies/privacy")
  end

  # #806: the flat run is three labeled columns. The headings are real
  # h2s in the footer nav, and the anonymous render keeps every link's
  # label and column order (the session variant is pinned below).
  test "GET / footer groups its links into labeled columns", %{conn: conn} do
    nav =
      conn
      |> get(~p"/")
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.query("nav[aria-label='Footer']")

    assert %LazyHTML{} = nav

    headings =
      nav
      |> LazyHTML.query("h2")
      |> Enum.map(fn heading ->
        heading
        |> LazyHTML.text()
        |> String.trim()
      end)

    assert headings == ["Product", "Resources", "Legal"]

    links =
      nav
      |> LazyHTML.query("a")
      |> Enum.map(fn link ->
        link
        |> LazyHTML.text()
        |> String.trim()
      end)

    assert links == [
             "Apps",
             "Pricing",
             "Sign in",
             "Agents",
             "Docs",
             # #1010: the comparison pages join the Resources column.
             "Compare",
             # #980: the hand-written roadmap joins the Resources column.
             "Roadmap",
             "Blog",
             "Terms",
             "Acceptable use",
             "Privacy"
           ]
  end

  # The footer follows the header's session awareness (#205): the
  # Product column swaps Sign in for the dashboard, and the Agents link
  # points at the signed-in agent settings — the only two cells that
  # move with the session.
  test "GET /about footer columns turn inward for a signed-in visitor", %{conn: conn} do
    {_user, session_conn} = SessionHelpers.user_with_session(conn)

    nav =
      session_conn
      |> get(~p"/about")
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.query("nav[aria-label='Footer']")

    assert %LazyHTML{} = nav

    links =
      nav
      |> LazyHTML.query("a")
      |> Enum.map(fn link ->
        link
        |> LazyHTML.text()
        |> String.trim()
      end)

    assert links == [
             "Apps",
             "Pricing",
             "Dashboard",
             "Agents",
             "Docs",
             # #1010: the comparison pages join the Resources column.
             "Compare",
             # #980: the hand-written roadmap joins the Resources column.
             "Roadmap",
             "Blog",
             "Terms",
             "Acceptable use",
             "Privacy"
           ]

    nav_text = LazyHTML.text(nav)
    refute nav_text =~ "Sign in"

    agents =
      nav
      |> LazyHTML.query("a")
      |> Enum.find(fn link ->
        text =
          link
          |> LazyHTML.text()
          |> String.trim()

        text == "Agents"
      end)

    assert LazyHTML.attribute(agents, "href") == ["/settings/agents"]
  end

  # Brand drop-in (#277): the nav carries the mark pair — the dark render
  # is the hero treatment, flipped by the Tailwind `dark:` variant — and
  # the root layout's head carries the favicon set (SVG pair + PNGs + ICO).
  # The chrome's home link is asserted on /catalog (the public chrome's
  # render), the landing's own header on /: both name the link regardless
  # of theme or width (aria-label on the chrome link; the landing's
  # wordmark span is always visible).
  test "GET / and /catalog carry the brand mark pair, favicon links, and a named home link", %{
    conn: conn
  } do
    conn = get(conn, ~p"/")
    html = html_response(conn, 200)

    assert html =~ ~s(src="/images/mark.svg")
    assert html =~ ~s(src="/images/mark-dark.svg")
    assert html =~ ~s(href="/images/favicon-dark.svg")
    assert html =~ ~s(href="/images/favicon.svg")
    assert html =~ ~s(href="/images/favicon-32.png")
    assert html =~ ~s(href="/images/favicon-16.png")
    assert html =~ ~s(href="/favicon.ico")

    # The chrome (public surfaces like /catalog) hides the wordmark below
    # 300px and the light mark in dark mode — the link's aria-label is the
    # one name that survives every combination.
    chrome = get(conn, ~p"/catalog")
    chrome_html = html_response(chrome, 200)

    assert chrome_html =~ ~s(src="/images/mark.svg")
    assert chrome_html =~ ~s(src="/images/mark-dark.svg")
    assert chrome_html =~ ~s(aria-label="FluxVale")
  end

  # The hero panel is an HTML dashboard preview, not a bitmap: FluxVale
  # chrome around a tidy signed-in dashboard with real catalog apps,
  # status pills, the deploy action, and a wallet chip. The mock is
  # aria-hidden; the sr-only line carries the honesty (#882 removed the
  # float chip layer, the spoken equivalent stays).
  test "GET / renders the hero dashboard mock with its sr-only description", %{conn: conn} do
    conn = get(conn, ~p"/")
    html = html_response(conn, 200)

    assert html =~ ~s(class="path">fluxvale.com</span>)
    assert html =~ ~s(data-testid="hero-mock")
    assert html =~ "Dashboard"
    assert html =~ "Deploy app"
    assert html =~ "Wallet"
    assert html =~ "Forgejo"
    assert html =~ "Umami"
    assert html =~ "Kavita"
    assert html =~ "forgejo.fluxvale.app"
    assert html =~ "umami.fluxvale.app"
    assert html =~ "kavita.fluxvale.app"
    assert html =~ "Running"
    assert html =~ "Sleeping"

    # The mock's spoken equivalent (the panel itself is aria-hidden;
    # the sr-only span sits outside it so screen readers reach it).
    assert html =~ "A preview of the dashboard with several apps running, not a screenshot."
    # The float chip layer is gone (#882 owner verdict) — and with it
    # the only element that carried the chip's classes.
    refute html =~ "float-chip"

    refute html =~ "hero-app-page-light.png"
    refute html =~ "hero-app-page-dark.png"
    refute html =~ "app.fluxvale.app"
    refute html =~ "ghostboard"
    refute html =~ "Update to v3.0 ready"
  end

  # The catalog band carries the two app cards — assert the content,
  # not class strings. The split anchors past the band's heading id, so
  # the identical mini-preview copy in the steps can't satisfy these.
  test "GET / renders the catalog band's two app cards", %{conn: conn} do
    conn = get(conn, ~p"/")
    html = html_response(conn, 200)

    band =
      html
      |> String.split("catalog-title")
      |> List.last()

    assert band =~ "Developer Tools"
    assert band =~ "Forgejo"
    assert band =~ "Media &amp; Entertainment"
    assert band =~ "Kavita"
  end

  # #205: GitHub-style session-aware root — a resolved session swaps the
  # landing for the dashboard LiveView, same URL, no redirect.
  test "GET / with a session renders the dashboard, not the landing", %{conn: conn} do
    {user, session_conn} = SessionHelpers.user_with_session(conn)

    conn = get(session_conn, ~p"/")
    html = html_response(conn, 200)

    assert html =~ "Dashboard"
    assert html =~ ~s(data-testid="dashboard-balance")
    assert html =~ ~s(data-testid="dashboard-runway")
    # The landing hero is gone; the signed-in chrome carries the user menu.
    refute html =~ ~r/<h1[^>]*>\s*Open source apps, running in minutes\./
    assert html =~ to_string(AccountsFixtures.primary_address!(user))
    assert html =~ ~s(data-testid="user-menu")
    assert conn.assigns[:page_title] == "FluxVale Dashboard"
  end

  # #831 D1: the gate is the dashboard arm of home/2, one nudge deep —
  # a nil stamp (the flow never walked) redirects to /onboarding; no
  # plug gates deep links. The stamped arm is the test above: every
  # session conn the helpers mint carries the :finish_onboarding stamp,
  # so the dashboard render keeps passing unchanged.
  test "GET / with an un-onboarded session redirects to the onboarding flow (#831)", %{
    conn: conn
  } do
    user = SessionHelpers.user!()
    session_conn = SessionHelpers.sign_in(conn, user)

    conn = get(session_conn, ~p"/")

    assert redirected_to(conn) == ~p"/onboarding"
  end

  # #887: the agent-first-run shape — nil stamp, but a live machine
  # credential and a first instance already landed. The gate renders
  # the dashboard (never redirects — OnboardingLive's done-arm
  # navigates back here, so a redirect would loop) and converges the
  # stamp on the way, so every later visit agrees without the
  # predicate.
  test "GET / with a signal-complete un-onboarded session renders the dashboard and converges (#887)",
       %{conn: conn} do
    user = SessionHelpers.user!()
    ApiPat.mint!(user, [])
    version = InstanceFixtures.app_version!()
    InstanceFixtures.local_cluster!()
    InstanceFixtures.instance!(version, user)
    session_conn = SessionHelpers.sign_in(conn, user)

    conn = get(session_conn, ~p"/")

    assert html_response(conn, 200) =~ ~s(data-testid="dashboard-balance")
    assert Ash.get!(User, user.id, authorize?: false).onboarded_at
  end

  test "GET /about renders the landing for anonymous visitors, canonical to /", %{conn: conn} do
    conn = get(conn, ~p"/about")
    html = html_response(conn, 200)

    assert html =~ ~r/<h1[^>]*>\s*Open source apps, running in minutes\./
    assert html =~ ~s(rel="canonical" href="https://fluxvale.com/")
  end

  # The launch SEO audit lean: `/` shipped no canonical — and og:url
  # emits only alongside one (FluxValeWeb.Seo). Self-canonical to `/`,
  # so /about's canonical target declares itself the same URL.
  test "GET / self-canonicalizes with og:url", %{conn: conn} do
    conn = get(conn, ~p"/")
    html = html_response(conn, 200)

    assert html =~ ~s(rel="canonical" href="https://fluxvale.com/")
    assert html =~ ~s(property="og:url" content="https://fluxvale.com/")
  end

  # #962: / and /about share the landing, so both declare the home card
  # with the card geometry and the description as the alt.
  test "GET / and /about declare the home card (#962)", %{conn: conn} do
    for path <- [~p"/", ~p"/about"] do
      html = html_response(get(conn, path), 200)

      assert html =~ ~s(property="og:image" content="https://fluxvale.com/images/og/home.png">)
      assert html =~ ~s(property="og:image:width" content="1200">)
      assert html =~ ~s(property="og:image:height" content="630">)

      assert html =~
               ~s(property="og:image:alt" content="Pick an open source app from the catalog and deploy it in minutes. Or hand it to your agent from Claude Code, Cursor, VS Code, or any MCP client. FluxVale keeps it running.">)
    end
  end

  test "GET /about for a signed-in visitor keeps the landing, swaps the chrome", %{conn: conn} do
    {user, session_conn} = SessionHelpers.user_with_session(conn)

    conn = get(session_conn, ~p"/about")
    html = html_response(conn, 200)

    assert html =~ ~r/<h1[^>]*>\s*Open source apps, running in minutes\./
    assert html =~ ~s(data-testid="user-menu")
    assert html =~ to_string(AccountsFixtures.primary_address!(user))
    # The signed-in landing points inward, not at sign-in.
    assert html =~ ~s(Your dashboard)
    refute html =~ ~r/class="[^"]*bg-primary[^"]*"[^>]*>\s*Sign in/
  end

  # #255: at 375px the header row (logo + surface links + theme trio +
  # menu) overflowed the viewport by ~133px, dropdown closed. Below sm
  # the app chrome hides its three header links (`hidden sm:block`) and
  # the user menu re-serves Catalog/Instances/Feedback (`sm:hidden`
  # rows) — a fold, not a removal: no width renders both copies, no
  # width loses them. Billing rides the menu at every width (#467) and
  # shows up here without a header copy at any width.
  test "GET / folds the chrome's surface links into the user menu below sm (#255)", %{
    conn: conn
  } do
    {_user, session_conn} = SessionHelpers.user_with_session(conn)

    conn = get(session_conn, ~p"/")
    html = html_response(conn, 200)

    # Header copies hide below sm…
    assert html =~ ~s(class="hidden sm:block")
    assert html =~ ~s(href="/apps")
    assert html =~ ~s(href="/instances")

    # …and the panel carries the folded rows alongside the every-width
    # Billing row.
    panel =
      html
      |> String.split(~s(data-testid="user-menu-panel"))
      |> List.last()

    assert panel =~ ~s(href="/apps")
    assert panel =~ ~s(href="/instances")
    # #980: the retired board's folded row points at GitHub
    # Discussions now. #991: the row opens Discussions in a new
    # tab, asserted on the anchor itself.
    assert [feedback_anchor] =
             Regex.run(~r{<a[^>]*href="#{FluxValeWeb.Discussions.url()}"[^>]*>}, panel)

    assert feedback_anchor =~ ~s(target="_blank")
    assert feedback_anchor =~ ~s(rel="noopener")
    assert panel =~ ~s(href="/billing")
    assert panel =~ "sm:hidden"
  end

  # The landing chrome never had the surface links, so its menu stays
  # fold-free — `app_links` is the app chrome's flag alone. Pricing
  # left the menu entirely (#551): the public chrome's header and
  # footer carry the page instead.
  test "GET /about for a signed-in visitor keeps the menu fold-free (#255)", %{conn: conn} do
    {_user, session_conn} = SessionHelpers.user_with_session(conn)

    conn = get(session_conn, ~p"/about")
    html = html_response(conn, 200)

    panel =
      html
      |> String.split(~s(data-testid="user-menu-panel"))
      |> List.last()
      # Bound the panel: the unbounded tail would sweep in the landing
      # band's own Pricing button below it.
      |> String.split("</details>")
      |> List.first()

    refute panel =~ ~s(href="/apps")
    refute panel =~ ~s(href="/instances")
    refute panel =~ ~s(href="/pricing")
    assert panel =~ ~s(href="/billing")
  end

  # #551: Pricing and About left the menu — the signed-in app chrome
  # renders no /pricing link at all (the dashboard body links none and
  # the app chrome has no footer). The pages stay public: /pricing via
  # the public chrome's header and footer, /about via the landing.
  test "GET / (signed in) renders no Pricing menu row (#551)", %{
    conn: conn
  } do
    {_user, session_conn} = SessionHelpers.user_with_session(conn)

    conn = get(session_conn, ~p"/")
    html = html_response(conn, 200)

    assert length(String.split(html, ~s(href="/pricing"))) - 1 == 0

    panel =
      html
      |> String.split(~s(data-testid="user-menu-panel"))
      |> List.last()

    refute panel =~ ~s(href="/pricing")
    refute panel =~ "About FluxVale"
    assert panel =~ ~s(href="/billing")
  end

  # #396 + #558: the band points at /pricing and renders the cheapest
  # compute class's rate with storage named as its own per-GB charge —
  # expectation computed from a Size read, never a literal.
  test "GET / pricing band links at /pricing with the computed floor rate (#396)", %{conn: conn} do
    PricingFixtures.size!(monthly_cents: 401)
    PricingFixtures.size!(monthly_cents: 177)

    sizes =
      Size
      |> Ash.Query.for_read(:read, %{}, actor: nil)
      |> Ash.Query.sort(:monthly_cents)
      |> Ash.read!()

    floor = Pricing.format_usd(Enum.min_by(sizes, & &1.monthly_cents).monthly_cents)

    conn = get(conn, ~p"/")
    html = html_response(conn, 200)

    assert html =~ "See full pricing"
    assert html =~ ~s(href="/pricing")
    assert html =~ "Compute starts at #{floor}/mo plus per-GB storage"
    assert html =~ "billed hourly while running"
  end

  # The empty-table branch: an unseeded DB renders the band without the
  # floor line (the controller passes nil), never a crash.
  test "GET / pricing band hides the floor line on an unseeded table (#396)", %{conn: conn} do
    conn = get(conn, ~p"/")
    html = html_response(conn, 200)

    assert html =~ "See full pricing"
    refute html =~ "Compute starts at"
  end

  # The band's floor gate is a nil-check, not a truthy one (#398 fix
  # round): monthly_cents allows 0, and a $0 floor is still a floor.
  test "GET / pricing band renders a zero-priced floor", %{conn: conn} do
    PricingFixtures.size!(monthly_cents: 0)

    html = html_response(get(conn, ~p"/"), 200)

    assert html =~ "Compute starts at #{Pricing.format_usd(0)}/mo plus per-GB storage"
  end

  # #396: the landing carries the Pricing link in the header nav, the
  # band CTA, and the footer. Whitespace-tolerant matching: the
  # nav_link slot renders with newlines around the label.
  test "GET / carries the Pricing nav, band CTA, and footer links (#396)", %{conn: conn} do
    conn = get(conn, ~p"/")
    html = html_response(conn, 200)

    body =
      html
      |> String.split("<body>")
      |> List.last()

    assert length(String.split(body, ~s(href="/pricing"))) - 1 == 3
    assert body =~ ~r/href="\/pricing"[^>]*>\s*Pricing\s*<\/a>/
  end

  # #962: the landing serves the Organization + WebSite graph — the one
  # public page that shipped no structured data. Decoded, never grepped:
  # types, names, urls, logo, and the absence of invented claims.
  test "GET / serves the Organization + WebSite JSON-LD graph (#962)", %{conn: conn} do
    conn = get(conn, ~p"/")
    html = html_response(conn, 200)

    assert [_match, encoded] = Regex.run(~r/id="ld-json-organization">(.*?)<\/script>/s, html)
    data = Jason.decode!(encoded)

    assert data["@context"] == "https://schema.org"

    assert [%{"@type" => "Organization"} = org, %{"@type" => "WebSite"} = website] =
             data["@graph"]

    assert org["name"] == "FluxVale"
    assert org["url"] == "https://fluxvale.com"
    assert org["logo"] == "https://fluxvale.com/images/fluxvale-mark-512.png"
    assert website["name"] == "FluxVale"
    assert website["url"] == "https://fluxvale.com"

    # No invented claims: no social profiles, no site search.
    refute Map.has_key?(org, "sameAs")
    refute Map.has_key?(data, "potentialAction")
  end

  # #962: the signed-in arm is not a crawler surface — the dashboard
  # render must not pick the landing's graph up.
  test "GET / signed-in (the dashboard arm) serves no landing JSON-LD (#962)", %{conn: conn} do
    {_user, session_conn} = SessionHelpers.user_with_session(conn)

    html = html_response(get(session_conn, ~p"/"), 200)

    assert html =~ ~s(data-testid="dashboard-balance")
    refute html =~ "ld-json-organization"
  end

  # #962: the sign-up hand-off is captured on the click itself. Both
  # "Get started" links (the hero button and the dashboard way card)
  # carry the Umami event, inert until Umami is configured in production.
  test "GET / carries the Umami get-started event on both sign-up CTAs (#962)", %{conn: conn} do
    html = html_response(get(conn, ~p"/"), 200)

    assert length(Regex.scan(~r/data-umami-event="landing get started clicked"/, html)) == 2
  end

  # The way card's label swaps with the session ("Open the dashboard",
  # target the dashboard), so the event attribute must drop with it. A
  # signed-in dashboard click is not get-started intent.
  test "GET /about signed-in drops the get-started event from the way card (#962)", %{
    conn: conn
  } do
    {_user, session_conn} = SessionHelpers.user_with_session(conn)

    html = html_response(get(session_conn, ~p"/about"), 200)

    assert html =~ ~s(Your dashboard)
    refute html =~ ~s(data-umami-event="landing get started clicked")
  end
end
