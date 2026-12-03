defmodule FluxValeWeb.CatalogControllerTest do
  @moduledoc false
  # Sync: a seed writes shared rows, so it must not overlap another test.

  use FluxValeWeb.ConnCase, async: false

  alias FluxVale.Accounts
  alias FluxVale.Catalog.App
  alias FluxVale.Catalog.AppVersion.SetSortKey
  alias FluxVale.Catalog.Category
  alias FluxVale.Pricing
  alias FluxVale.Pricing.Size
  alias FluxVale.Seeds
  alias FluxVale.Seeds.CatalogData
  alias FluxVale.TestSupport.AccountsFixtures
  alias FluxVale.TestSupport.InstanceFixtures
  alias FluxVale.TestSupport.PricingFixtures
  alias FluxVale.TestSupport.SessionHelpers

  # Catalog fixture, mirroring the CatalogLive tests: actions with
  # `authorize?: false` (test preconditions ride the bootstrap posture).
  defp catalog_app!(attrs \\ %{}) do
    n = System.unique_integer()

    category =
      Category.create!(
        %{name: "Developer Tools #{n}", slug: "tools-#{n}", description: "Build things"},
        authorize?: false
      )

    base_attrs = %{
      name: "Forgejo #{n}",
      slug: "forgejo-#{n}",
      tagline: "Painless self-hosted Git",
      category_id: category.id
    }

    overrides = Map.new(attrs)

    base_attrs
    |> Map.merge(overrides)
    |> App.create!(authorize?: false)
  end

  # HEEx text nodes escape & < > (and ") — the same escape the summary
  # rows got, so the FAQPage-vs-visible comparison is entity-safe.
  defp html_escape(text) do
    {:safe, iodata} = Phoenix.HTML.html_escape(text)
    IO.iodata_to_binary(iodata)
  end

  # The page's FAQ questions and answers, scanned in document order from
  # the rendered HTML. The rows are the page's only <summary> spans and
  # its only `[overflow-wrap:anywhere]` paragraphs (caveats are list
  # items), so this is exactly what a reader sees — the markup the
  # FAQPage must mirror.
  defp visible_faq_questions(html) do
    ~r{<summary[^>]*>\s*<span[^>]*>(.*?)</span>}s
    |> Regex.scan(html)
    |> Enum.map(fn [_full, question] -> question end)
  end

  defp visible_faq_answers(html) do
    ~r{<p class="\[overflow-wrap:anywhere\]">(.*?)</p>}s
    |> Regex.scan(html)
    |> Enum.map(fn [_full, answer] -> answer end)
  end

  describe "GET /catalog" do
    test "renders category-grouped app cards for anonymous visitors", %{conn: conn} do
      # icon_url exercises the SSR tile's img arm — the LiveView twin
      # covers it, this file didn't (#277 T4 review).
      app = catalog_app!(icon_url: "/images/catalog/forgejo/icon.svg")

      conn = get(conn, ~p"/catalog")
      html = html_response(conn, 200)

      assert html =~ "App catalog"
      assert html =~ app.name
      assert html =~ app.tagline
      assert html =~ ~s(href="/catalog/#{app.slug}")
      assert html =~ ~s(src="/images/catalog/forgejo/icon.svg")
    end

    # #462: the anonymous chrome's sign-in links carry the page back
    # through sign-in (the chrome attr threads MaybeResolveUser's assign).
    test "anonymous chrome sign-in links carry the return path", %{conn: conn} do
      app = catalog_app!()

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert html =~ ~s(href="/sign-in?return_to=%2Fcatalog%2F#{app.slug}")
    end

    test "renders the empty state", %{conn: conn} do
      conn = get(conn, ~p"/catalog")

      assert html_response(conn, 200) =~ "No apps in the catalog yet"
    end

    test "signed-in visitors see the same page — the read is public, not gated", %{conn: conn} do
      {user, signed_conn} = SessionHelpers.user_with_session(conn)
      app = catalog_app!()

      result = get(signed_conn, ~p"/catalog")

      # Same page plus the display-only chrome: email + sign-out.
      html = html_response(result, 200)
      assert html =~ app.name
      assert html =~ to_string(AccountsFixtures.primary_address!(user))
    end

    test "a non-canonical host renders the noindex meta + header", %{conn: conn} do
      conn = get(%{conn | host: "staging.fluxvale.com"}, ~p"/catalog")

      assert get_resp_header(conn, "x-robots-tag") == ["noindex, nofollow"]
      assert html_response(conn, 200) =~ ~s(name="robots" content="noindex, nofollow")
    end

    test "meta: branded title, description, canonical, and OG/Twitter tags", %{conn: conn} do
      catalog_app!()

      html =
        conn
        |> get(~p"/catalog")
        |> html_response(200)

      # live_title renders <title data-default="FluxVale">…</title> — the
      # content is the full branded string the controller assigned.
      assert [_match, title] = Regex.run(~r{<title[^>]*>(.*)</title>}s, html)
      assert title == "App catalog · FluxVale"
      refute title =~ "Phoenix"
      # phx-r sits on rendered elements — assert on attribute pairs, not
      # the full tag.
      assert html =~
               ~s(name="description" content="A curated catalog of open source apps, ready to run in minutes.")

      assert html =~ ~s(rel="canonical" href="https://fluxvale.com/catalog")
      assert html =~ ~s(property="og:title" content="App catalog · FluxVale")
      # The index card (#962) — not the default image.
      assert html =~ ~s(property="og:image" content="https://fluxvale.com/images/og/catalog.png">)
      assert html =~ ~s(property="og:image:width" content="1200">)
      assert html =~ ~s(property="og:image:height" content="630">)

      assert html =~
               ~s(property="og:image:alt" content="A curated catalog of open source apps, ready to run in minutes.">)

      assert html =~ ~s(name="twitter:card" content="summary_large_image")
    end

    test "the canonical host carries no noindex marker", %{conn: conn} do
      conn = get(%{conn | host: "fluxvale.com"}, ~p"/catalog")
      html = html_response(conn, 200)

      assert get_resp_header(conn, "x-robots-tag") == []
      refute html =~ "noindex"
    end

    # #398 + #558: the cards carry the compute floor — "from $X/mo ·
    # billed hourly plus storage", the same computed number on every
    # card (any app at the same compute class costs the same; storage
    # prices per GB on top, so the copy says so). Expectation from a
    # Size read, never a literal.
    test "cards carry the computed from-price floor", %{conn: conn} do
      catalog_app!()
      PricingFixtures.size!(monthly_cents: 701)
      PricingFixtures.size!(monthly_cents: 233)

      sizes =
        Size
        |> Ash.Query.for_read(:read, %{}, actor: nil)
        |> Ash.read!()

      cheapest = Enum.min_by(sizes, & &1.monthly_cents)

      conn = get(conn, ~p"/catalog")
      html = html_response(conn, 200)

      assert html =~
               "from #{Pricing.format_monthly_rate(cheapest.monthly_cents)} plus storage"

      assert html =~ ~s(data-testid="from-price")
    end

    # The reprice follows: a fixture Size update moves the card number —
    # the floor is computed at request time, never cached or literal.
    test "the from-price follows a fixture reprice", %{conn: conn} do
      catalog_app!()
      cheapest = PricingFixtures.size!(monthly_cents: 233)
      PricingFixtures.size!(monthly_cents: 701)

      assert html_response(get(conn, ~p"/catalog"), 200) =~
               "from #{Pricing.format_monthly_rate(233)} plus storage"

      Size.update!(cheapest, %{monthly_cents: 99}, authorize?: false)

      html = html_response(get(conn, ~p"/catalog"), 200)

      assert html =~ "from #{Pricing.format_monthly_rate(99)} plus storage"
      refute html =~ "from #{Pricing.format_monthly_rate(233)} plus storage"
    end

    # The empty-table branch: an unseeded table renders the cards
    # without the from-price line (the controller passes nil), never a
    # crash.
    test "cards hide the from-price line on an unseeded table", %{conn: conn} do
      catalog_app!()

      html = html_response(get(conn, ~p"/catalog"), 200)

      assert html =~ "App catalog"
      refute html =~ "data-testid=\"from-price\""
    end

    # The gate is a nil-check, not a truthy one: monthly_cents allows 0,
    # and a $0 floor is still a floor.
    test "a zero-priced floor still renders the from-price line", %{conn: conn} do
      catalog_app!()
      PricingFixtures.size!(monthly_cents: 0)

      html = html_response(get(conn, ~p"/catalog"), 200)

      assert html =~ "from #{Pricing.format_monthly_rate(0)} plus storage"
    end
  end

  describe "GET /catalog/:slug" do
    # The S2 hero's happy path (#611 plan §6.3): every curated slot
    # filled, so the present-arm of each conditional is asserted once
    # here and the absent-arms get their own tests below.
    test "renders the hero: eyebrow, title, lead, curated prose, link row, both cards", %{
      conn: conn
    } do
      version =
        InstanceFixtures.app_version!(
          published_at: DateTime.add(DateTime.utc_now(), -3, :day),
          default_cpu_cores: Decimal.new("0.5"),
          default_memory_mb: 512,
          default_storage_gb: 10
        )

      app_row = Ash.load!(version, [app: :category], authorize?: false).app

      Category.update!(
        app_row.category,
        %{audience: "A fit for teams that want their own source control."},
        authorize?: false
      )

      app =
        App.update!(
          app_row,
          %{
            icon_url: "/images/catalog/forgejo/icon.svg",
            description: "A git forge with issues and pull requests.\nSecond authored paragraph.",
            source_url: "https://example.com/src",
            docs_url: "https://example.com/docs",
            community_url: "https://example.com/community",
            caveats: [
              "Git works over HTTPS only. SSH pushes and pulls are disabled on every instance.",
              "Email sending is off until you enable it with SMTP settings at deploy."
            ],
            alternatives: ["GitHub", "GitLab"]
          },
          authorize?: false
        )

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      # Hero shape: back link, category eyebrow, display title, lead.
      assert html =~ ~s(href="/catalog")
      assert html =~ app_row.category.name
      assert html =~ "#{app.name} hosting"

      # The icon-led title row (plan §3, review ruling): the tile
      # renders the icon decoratively — the h1 names the app.
      assert html =~ ~s(data-testid="app-icon")

      assert [_tile_with_img] =
               Regex.run(
                 ~r{data-testid="app-icon"[^>]*>\s*<img[^>]*src="/images/catalog/forgejo/icon\.svg"[^>]*alt=""},
                 html
               )

      assert html =~ "Managed #{app.name}, ready in minutes."
      assert html =~ "A git forge with issues and pull requests."

      # Curated slots (S1 metadata): audience, caveats, alternatives.
      assert html =~ "A fit for teams that want their own source control."
      assert html =~ "Worth knowing"

      for caveat <- app.caveats, do: assert(html =~ caveat)

      assert html =~ "An alternative to GitHub and GitLab."

      # Link row: every exit with its URL. The FAQ anchor is S3's —
      # in-page, so it must NOT open a new tab (the external rows do).
      assert html =~ ~s(href="https://example.com/src")
      assert html =~ "Source"
      assert html =~ ~s(href="https://example.com/docs")
      assert html =~ "Docs"
      assert html =~ ~s(href="https://example.com/community")
      assert html =~ "Community"

      assert [faq_link] = Regex.run(~r{<a[^>]*href="#faq"[^>]*>}, html)
      refute faq_link =~ "target="

      for external <- ["https://example.com/src", "https://example.com/docs"] do
        assert [_link] = Regex.run(~r{<a[^>]*href="#{external}"[^>]*target="_blank"}, html)
      end

      # Pricing card: the rate and specs from the same seams the deploy
      # stepper prices through (the S2 done-when), never literals.
      loaded = Ash.load!(version, :recommended_size, authorize?: false)
      rates = Pricing.version_rates(loaded)

      assert html =~ "Starts at"
      assert html =~ "#{Pricing.format_usd(rates.monthly_cents)}/mo"
      assert html =~ "billed hourly from your wallet"
      assert html =~ "Recommended size"
      assert html =~ "0.5 CPU"
      assert html =~ "512 MB RAM"
      assert html =~ "10 GB storage"

      amount = Pricing.format_usd(Accounts.welcome_grant_cents())
      assert html =~ "Start with #{amount} in welcome credit"
      assert html =~ "Free HTTPS on a fluxvale.app address"
      assert html =~ "Sleeps when idle, wakes on the next visit"
      assert html =~ "Nightly backups to your own S3 bucket"

      assert html =~ ~s(href="/apps/#{app.slug}/deploy")
      assert html =~ "Deploy #{app.name}"
      assert html =~ "Monthly equivalent, billed hourly."

      # Facts card: version, relative age, the constants.
      assert html =~ ~s(data-testid="fact-version")
      assert html =~ "v#{version.version}"
      assert html =~ ~s(data-testid="fact-updated")
      assert html =~ "3d ago"
      assert html =~ "Nuremberg, EU"
      assert html =~ "Your S3 bucket"
    end

    # Omission is a designed state (plan §5): each curated slot
    # disappears without a layout hole.
    test "omits caveats, alternatives, and the community link when absent", %{conn: conn} do
      version = InstanceFixtures.app_version!()
      app = Ash.load!(version, [app: :category], authorize?: false).app

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert html =~ "#{app.name} hosting"
      refute html =~ "Worth knowing"
      refute html =~ "An alternative to"
      refute html =~ "Community"
    end

    # The tile's fallback (the catalog's icon-less idiom): the app's
    # initial rides where the img would.
    test "an icon-less app renders the initial in the hero tile", %{conn: conn} do
      version = InstanceFixtures.app_version!()
      app = Ash.load!(version, :app, authorize?: false).app

      refute app.icon_url

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert html =~ "#{app.name} hosting"

      assert [_tile_with_initial] =
               Regex.run(
                 ~r{data-testid="app-icon"[^>]*>\s*<span[^>]*>#{String.first(app.name)}</span>},
                 html
               )

      refute html =~ ~r{data-testid="app-icon"[^>]*>\s*<img}
    end

    # The nil fields are the sanctioned nullable shape (the OpenAPI
    # stance): a YAML `caveats:` null seeds nil through update, and
    # `nil != []` would let the for crash the public page — the hero
    # must treat nil exactly like the absent state (hostile-pass F1).
    test "nil caveats and alternatives render as absent, not a 500", %{conn: conn} do
      version = InstanceFixtures.app_version!()
      app_row = Ash.load!(version, [app: :category], authorize?: false).app

      app =
        App.update!(app_row, %{caveats: nil, alternatives: nil}, authorize?: false)

      assert is_nil(app.caveats)
      assert is_nil(app.alternatives)

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert html =~ "#{app.name} hosting"
      assert html =~ ~s(id="facts-card")
      refute html =~ "Worth knowing"
      refute html =~ "An alternative to"
    end

    # The audience line is category-owned: present and cleared on the
    # same app, so the absent-arm refutes a sentence the page carried.
    test "the category's audience line drops when cleared", %{conn: conn} do
      version = InstanceFixtures.app_version!()
      app_row = Ash.load!(version, [app: :category], authorize?: false).app

      # Hold the updated record: the clear must run against it, or the
      # nil-to-nil diff on the stale record is a no-op.
      category =
        Category.update!(app_row.category, %{audience: "A fit for note takers."},
          authorize?: false
        )

      assert html_response(get(conn, ~p"/catalog/#{app_row.slug}"), 200) =~
               "A fit for note takers."

      Category.update!(category, %{audience: nil}, authorize?: false)

      refute html_response(get(conn, ~p"/catalog/#{app_row.slug}"), 200) =~
               "A fit for note takers."
    end

    # The OIDC declaration is per-version: either surface counts (the
    # oidc_callback_path stance), Pocket ID itself declares neither.
    test "the Pocket ID checklist row and SSO fact ride the version's OIDC declaration", %{
      conn: conn
    } do
      wired = InstanceFixtures.app_version!(oidc_callback_path: "/signin-oidc")
      wired_app = Ash.load!(wired, :app, authorize?: false).app

      html = html_response(get(conn, ~p"/catalog/#{wired_app.slug}"), 200)

      assert html =~ "Sign in with your Pocket ID"
      assert html =~ ~s(data-testid="fact-sso")

      bare = InstanceFixtures.app_version!()
      bare_app = Ash.load!(bare, :app, authorize?: false).app

      bare_html = html_response(get(conn, ~p"/catalog/#{bare_app.slug}"), 200)

      refute bare_html =~ "Sign in with your Pocket ID"
      refute bare_html =~ ~s(data-testid="fact-sso")
    end

    test "the WebDAV checklist row and File access fact ride app.file_access", %{conn: conn} do
      version = InstanceFixtures.app_version!(file_access: true)
      app = Ash.load!(version, :app, authorize?: false).app

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert html =~ "Move files in over WebDAV"
      assert html =~ ~s(data-testid="fact-file-access")

      plain = InstanceFixtures.app_version!()
      plain_app = Ash.load!(plain, :app, authorize?: false).app

      plain_html = html_response(get(conn, ~p"/catalog/#{plain_app.slug}"), 200)

      refute plain_html =~ "Move files in over WebDAV"
      refute plain_html =~ ~s(data-testid="fact-file-access")
    end

    # The pre-#125 shape (nil recommended_size) hides the whole rate
    # group — "Starts at" without a figure is meaningless — while the
    # specs and CTA stay (the price_badge rule, never a crash).
    test "a sizeless newest version hides the rate, keeps specs and CTA", %{conn: conn} do
      version = InstanceFixtures.app_version!()
      app = Ash.load!(version, :app, authorize?: false).app

      # States actions can't produce: the pre-#125 shape — nil size.
      Ash.Seed.seed!(FluxVale.Catalog.AppVersion, %{
        version: "9.9.9",
        sort_key: SetSortKey.key("9.9.9"),
        image: "test/image:9.9",
        port: 3000,
        app_id: app.id
      })

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      refute html =~ "Starts at"
      assert html =~ "Recommended size"
      assert html =~ "v9.9.9"
      assert html =~ ~s(data-testid="deploy-cta")

      # S5: the sizeless shape omits the offer too — the same rate seam
      # prices the card and the markup, and there is no figure to ground.
      assert [_match, encoded] = Regex.run(~r/id="ld-json-app">(.*?)<\/script>/s, html)
      data = Jason.decode!(encoded)
      refute Map.has_key?(data, "offers")
    end

    # No versions: the pricing card and CTA hide (the authenticated
    # page's rule), the facts card stays with its constant rows.
    test "an app with no versions hides the pricing card and CTA, keeps the facts card", %{
      conn: conn
    } do
      app = catalog_app!()

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert html =~ "#{app.name} hosting"
      refute html =~ ~s(id="pricing-card")
      refute html =~ ~s(data-testid="deploy-cta")
      refute html =~ "Recommended size"
      assert html =~ ~s(id="facts-card")
      assert html =~ "Nuremberg, EU"
      assert html =~ "Your S3 bucket"
      refute html =~ ~s(data-testid="fact-version")
      refute html =~ ~s(data-testid="fact-updated")

      # S3: the closing CTA keeps its heading and the ghost browse
      # link, drops the deploy button (the same no-versions rule).
      assert html =~ ~s(data-testid="cta-section")
      assert html =~ "Ready to run #{app.name}?"
      refute html =~ ~s(data-testid="cta-deploy")
      assert html =~ ~s(data-testid="cta-browse")
    end

    # #962: the sign-up hand-off is captured on the click itself. Both
    # deploy CTAs (pricing card and closing) carry the Umami event pair,
    # inert until Umami is configured in production.
    test "both deploy CTAs carry the Umami click event with the app slug", %{conn: conn} do
      version = InstanceFixtures.app_version!()
      app = Ash.load!(version, :app, authorize?: false).app

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert length(Regex.scan(~r/data-umami-event="catalog deploy clicked"/, html)) == 2
      assert length(Regex.scan(~r/data-umami-event-app="#{app.slug}"/, html)) == 2
    end

    # S3's done-when (plan §10): a bare app — no curated content, no
    # declarations, a fixture rate — renders the hero plus four
    # complete generated sections. No empty state, nothing missing.
    test "a bare app renders all four generated sections with no empty state", %{conn: conn} do
      version = InstanceFixtures.app_version!(default_storage_gb: 0)
      app = Ash.load!(version, [app: :category], authorize?: false).app

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      # Benefits: the seven platform constants and the trailing link.
      assert html =~ ~s(data-testid="benefits-section")
      assert length(Regex.scan(~r/data-testid="benefit-row"/, html)) == 7
      assert html =~ "Benefits of hosting #{app.name} on FluxVale"
      assert html =~ ~s(href="/docs/getting-started/first-app")
      assert html =~ "How FluxVale works"

      # FAQ: the hero's anchor lands, both columns render their
      # constants, and data ownership is the one open row (D11). The
      # scroll margin clears the sticky 57px chrome (the flash band's
      # own top-18 reasoning).
      assert html =~ ~s(id="faq")
      assert html =~ ~s(href="#faq")
      assert html =~ ~s(scroll-mt-16)
      assert html =~ "Frequently asked questions"
      assert html =~ ~s(data-testid="faq-setup-column")
      assert html =~ ~s(data-testid="faq-about-column")

      for question <-
            Enum.concat(
              [
                "How do I set up #{app.name}?",
                "Do I need my own server or Docker?",
                "What does #{app.name} cost?",
                "Does it stop when nobody uses it?",
                "How do I back it up?"
              ],
              [
                "Who owns the data I keep on FluxVale?",
                "Can I export my data and leave?",
                "Which region does it run in?"
              ]
            ) do
        assert html =~ question
      end

      # No alternatives on a bare app, so the replace row drops.
      refute html =~ "What does #{app.name} replace?"

      assert length(Regex.scan(~r/<details[^>]*\bopen\b/, html)) == 1
      assert html =~ "The platform takes no copies."

      # Similar apps: one app in the category, so the browse card —
      # no invented similarity.
      assert html =~ ~s(data-testid="similar-section")
      assert html =~ ~s(data-testid="browse-card")
      refute html =~ ~s(data-testid="similar-from-price")

      # Closing CTA: the credit line from code, both buttons.
      amount = Pricing.format_usd(Accounts.welcome_grant_cents())
      assert html =~ "New accounts start with #{amount} in welcome credit."
      assert html =~ ~s(data-testid="cta-deploy")
      assert html =~ "Deploy #{app.name}"

      # S4: the curated sections omit on a bare app — absent means
      # absent, no empty state, no gap (plan §5).
      refute html =~ ~s(data-testid="in-action-section")
      refute html =~ ~s(data-testid="features-section")
    end

    # S4's curated sections: screenshots and feature cards from the S1
    # metadata render between the hero and the generated benefits, in
    # plan order (§6.3) — proof and capabilities, each self-omitting.
    test "renders in action and features between the hero and benefits, in plan order", %{
      conn: conn
    } do
      version = InstanceFixtures.app_version!()
      app_row = Ash.load!(version, [app: :category], authorize?: false).app

      app =
        App.update!(
          app_row,
          %{
            in_action_intro: "The real interface, captured from a running instance.",
            screenshots: [
              %{
                src: "/images/catalog/#{app_row.slug}/repository-list.webp",
                alt: "The repository list inside a running #{app_row.name} instance",
                caption: "Repositories with search and filters"
              },
              %{
                src: "/images/catalog/#{app_row.slug}/settings.webp",
                alt: "The instance settings page"
              }
            ],
            features: [
              %{
                icon: "hero-archive-box",
                title: "Repositories",
                body: "Host your git repositories with mirrors and protected tags."
              },
              %{
                icon: "hero-arrow-path",
                title: "Pull requests",
                body: "Review changes line by line and merge them when ready."
              },
              %{
                icon: "hero-bolt",
                title: "Actions CI",
                body: "Run build workflows on every push with the built-in runner."
              },
              %{
                icon: "hero-user-group",
                title: "Issue tracking",
                body: "Track bugs and ideas with labels, milestones and assignees."
              }
            ]
          },
          authorize?: false
        )

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      # In action: heading, authored intro, the image contract, the
      # authored caption (and none for the caption-less second shot).
      assert html =~ ~s(data-testid="in-action-section")
      assert html =~ "In action"
      assert html =~ "#{app.name} in action"
      assert html =~ "The real interface, captured from a running instance."

      # The share card (#962): the first screenshot rides the head with
      # its own alt and the pinned screenshot geometry.
      assert html =~
               ~s(property="og:image" content="https://fluxvale.com/images/catalog/#{app.slug}/repository-list.webp">)

      assert html =~ ~s(property="og:image:width" content="1440">)
      assert html =~ ~s(property="og:image:height" content="900">)

      assert html =~
               ~s(property="og:image:alt" content="The repository list inside a running #{app.name} instance">)

      assert html =~ ~s(class="mt-10 grid gap-4 sm:grid-cols-2")
      assert length(Regex.scan(~r/data-testid="screenshot-frame"/, html)) == 2
      assert html =~ ~s(src="/images/catalog/#{app.slug}/repository-list.webp")
      assert html =~ ~s(alt="The repository list inside a running #{app.name} instance")
      assert html =~ ~s(loading="lazy")
      assert html =~ ~s(decoding="async")
      assert html =~ ~s(width="1440")
      assert html =~ ~s(height="900")
      assert html =~ "Repositories with search and filters"

      # Features: four cards with their allowlisted icons.
      assert html =~ ~s(data-testid="features-section")
      assert html =~ "Features"
      assert html =~ "What you can do with #{app.name}"
      assert length(Regex.scan(~r/data-testid="feature-card"/, html)) == 4
      assert html =~ "hero-archive-box"

      # Plan order (§6.3): in action before features before benefits.
      order =
        for testid <- ["in-action-section", "features-section", "benefits-section"] do
          case :binary.match(html, "data-testid=\"#{testid}\"") do
            {index, _length} -> index
            :nomatch -> flunk("expected the #{testid} section on the page")
          end
        end

      assert order == Enum.sort(order)
    end

    # The setup column's first answer is the first-run guidance, and
    # the OIDC row carries its guide link (the FAQ row's link arm).
    test "the FAQ setup column reads first-run guidance and links the SSO guide", %{conn: conn} do
      version =
        InstanceFixtures.app_version!(
          first_run: %{
            pattern: :first_registered_user_admin,
            env: %{},
            forbidden_env: [],
            guidance: "Open the URL and register the first account."
          },
          oidc_callback_path: "/signin-oidc"
        )

      app = Ash.load!(version, :app, authorize?: false).app

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert html =~ "Open the URL and register the first account."
      refute html =~ "ready to use out of the box"
      assert html =~ "Can I sign in with my Pocket ID?"
      assert html =~ ~s(href="/docs/guides/sso")
      assert html =~ "Read the SSO guide"
    end

    # The about column's replace row, and App.faq appended there —
    # once on the page, never duplicated into the setup column.
    test "the FAQ about column carries the replace row and appends App.faq once", %{conn: conn} do
      version = InstanceFixtures.app_version!()
      app_row = Ash.load!(version, [app: :category], authorize?: false).app

      app =
        App.update!(
          app_row,
          %{
            alternatives: ["GitHub", "GitLab"],
            faq: [
              %{
                question: "Does SSH work?",
                answer: "No. Git runs over HTTPS only on every instance."
              }
            ]
          },
          authorize?: false
        )

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert html =~ "What does #{app.name} replace?"
      assert html =~ "An alternative to GitHub and GitLab."

      # S5 note: the question's text also rides the FAQPage JSON-LD, so
      # count the rendered rows — exactly one summary carries it.
      assert length(Regex.scan(~r/<summary[^>]*>.*?Does SSH work\?/s, html)) == 1

      assert html =~ "No. Git runs over HTTPS only on every instance."
    end

    # Similar apps (D6): same-category peers 2-up, self excluded, name
    # order, capped at 4 — and the peers' from-price is the computed
    # floor, the same number on every card.
    test "similar apps render same-category peers in name order, capped at 4", %{conn: conn} do
      version = InstanceFixtures.app_version!()
      app = Ash.load!(version, [app: :category], authorize?: false).app

      # Inserted shuffled; Zebra sits past the cap. One peer has no
      # icon (the initial arm) and one has no tagline (the row drops).
      # Names carry the test's unique suffix: app names are globally
      # unique (apps_unique_name_index) and four of these are real
      # seeded app names, so a bare name races any concurrent catalog
      # seed (#667 — a duplicate key, or 40P01 when both inserts are
      # still in flight).
      n = System.unique_integer([:positive])

      peer_specs = [
        {"Umami", [tagline: "A peer app", icon_url: "/images/catalog/forgejo/icon.svg"]},
        {"Memos", [tagline: nil, icon_url: "/images/catalog/vikunja/icon.png"]},
        {"Kavita", [tagline: "A peer app", icon_url: nil]},
        {"ActualBudget", [tagline: "A peer app", icon_url: "/images/catalog/vikunja/icon.png"]},
        {"Zebra", [tagline: "A peer app", icon_url: "/images/catalog/forgejo/icon.svg"]}
      ]

      for {prefix, overrides} <- peer_specs do
        App.create!(
          %{
            name: "#{prefix} #{n}",
            slug: "#{String.downcase(prefix)}-#{n}",
            tagline: Keyword.get(overrides, :tagline),
            icon_url: Keyword.get(overrides, :icon_url),
            category_id: app.category.id
          },
          authorize?: false
        )
      end

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      rendered =
        ~r{data-testid="similar-([a-z]+)-\d+"}
        |> Regex.scan(html)
        |> Enum.map(fn [_full, slug] -> slug end)

      assert rendered == ["actualbudget", "kavita", "memos", "umami"]
      refute html =~ ~s(data-testid="browse-card")

      floor = Pricing.from_price_cents()
      assert html =~ "From #{Pricing.format_usd(floor)}/mo plus storage"
      assert html =~ ~s(data-testid="similar-from-price")
    end

    # One peer is still the browse-card case (a lone card would read
    # as a claim of similarity the catalog cannot make).
    test "a single peer still shows the browse card", %{conn: conn} do
      version = InstanceFixtures.app_version!()
      app = Ash.load!(version, [app: :category], authorize?: false).app
      n = System.unique_integer()

      App.create!(
        %{name: "Peer", slug: "peer-#{n}", tagline: "A peer app", category_id: app.category.id},
        authorize?: false
      )

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert html =~ ~s(data-testid="browse-card")
      assert html =~ ~s(href="/catalog")
      refute html =~ ~s(data-testid="similar-peer-)
    end

    # The index rule: an unseeded pricing table hides the from-price
    # footer (here with peers, so the peer cards render without it).
    test "peer cards hide the from-price footer on an unseeded pricing table", %{conn: conn} do
      n = System.unique_integer()

      category =
        Category.create!(%{name: "Peers #{n}", slug: "peers-#{n}"}, authorize?: false)

      for name <- ["Beta", "Gamma"] do
        App.create!(
          %{
            name: name,
            slug: "#{String.downcase(name)}-#{n}",
            tagline: "A peer app",
            category_id: category.id
          },
          authorize?: false
        )
      end

      app =
        App.create!(
          %{name: "Alpha", slug: "alpha-#{n}", tagline: "A peer app", category_id: category.id},
          authorize?: false
        )

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert html =~ ~s(data-testid="similar-beta-#{n}")
      assert html =~ ~s(data-testid="similar-gamma-#{n}")
      refute html =~ ~s(data-testid="similar-from-price")
    end

    # The generated sections' two doc links are literal paths (content
    # pages, not route helpers) — pin both targets resolve so a renamed
    # guide fails here, not as a 404 on every app page.
    test "the benefits and FAQ doc links resolve", %{conn: conn} do
      version = InstanceFixtures.app_version!(oidc_callback_path: "/signin-oidc")
      app = Ash.load!(version, :app, authorize?: false).app

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert html =~ ~s(href="/docs/getting-started/first-app")
      assert html =~ ~s(href="/docs/guides/sso")

      for path <- ["/docs/getting-started/first-app", "/docs/guides/sso"] do
        response = get(conn, path)
        assert html_response(response, 200) =~ "<"
      end
    end

    test "a version without published_at hides the Updated row", %{conn: conn} do
      version = InstanceFixtures.app_version!()
      app = Ash.load!(version, :app, authorize?: false).app

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert html =~ ~s(data-testid="fact-version")
      refute html =~ ~s(data-testid="fact-updated")
    end

    # PromEx is down in the test env, so the safe wrapper answers %{}
    # — no Wakes in row, never a crash (the catalog index's posture).
    test "absent wake data hides the Wakes in row", %{conn: conn} do
      version = InstanceFixtures.app_version!()
      app = Ash.load!(version, :app, authorize?: false).app

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      refute html =~ ~s(data-testid="fact-wakes")
    end

    # #611 S1+S2 (joined by #587's Umami entry): every seeded app
    # renders the hero off the real seed YAML, whatever the catalog
    # grows to — the app list is derived, never a literal. Curated
    # depth stays per-app honest: the retro-filled apps carry caveats
    # and alternatives; the absent-arms are pinned by the fixture
    # tests above, so no app's curation state is frozen here.
    test "every seeded app renders the hero", %{conn: conn} do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      seeded =
        for entry <- CatalogData.entries(),
            app <- entry.apps do
          app.slug
        end

      assert "forgejo" in seeded
      assert "umami" in seeded

      for slug <- seeded do
        html = html_response(get(conn, ~p"/catalog/#{slug}"), 200)

        assert html =~ "hosting"
        assert html =~ ~s(id="pricing-card")
        assert html =~ ~s(data-testid="deploy-cta")
      end

      # S3: every seeded app renders the four generated sections plus
      # the curated ones — the browse card is the under-two-peers
      # fallback, and #610 put a second app in Productivity (its pairs
      # reach one peer each), so every page still shows the card — the
      # honest result, not a bug. S7 ships the curated sections for
      # every seeded app, so they render everywhere.
      # S3: every seeded app renders the four generated sections plus
      # the curated ones. The browse card is the under-two-peers
      # fallback: #610 put a second app in Productivity (its pairs
      # reached one peer each) and #827 a third, so Productivity pages
      # now render two peer cards where the fallback used to sit —
      # the honest result, not a bug. S7 ships the curated sections
      # for every seeded app, so they render everywhere.
      {productivity, others} =
        Enum.split_with(seeded, &(&1 in ["memos", "vikunja", "linkwarden"]))

      for slug <- others do
        html = html_response(get(conn, ~p"/catalog/#{slug}"), 200)

        assert html =~ ~s(data-testid="benefits-section")
        assert html =~ ~s(data-testid="faq-section")
        assert html =~ ~s(data-testid="similar-section")
        assert html =~ ~s(data-testid="cta-section")
        assert html =~ ~s(data-testid="browse-card")
        assert html =~ ~s(data-testid="in-action-section")
        assert html =~ ~s(data-testid="features-section")
        # The seeded screenshots render by src path, so a renderer that
        # rewrites or drops the PNG sources cannot pass silently.
        assert html =~ ~s(/images/catalog/#{slug}/)
      end

      for slug <- productivity do
        html = html_response(get(conn, ~p"/catalog/#{slug}"), 200)

        assert html =~ ~s(data-testid="benefits-section")
        assert html =~ ~s(data-testid="faq-section")
        assert html =~ ~s(data-testid="similar-section")
        assert html =~ ~s(data-testid="cta-section")
        # Two same-category peers: the similar row carries their
        # cards, and the under-two-peers fallback is gone by design.
        assert html =~ ~s(data-testid="similar-from-price")
        refute html =~ ~s(data-testid="browse-card")
        assert html =~ ~s(data-testid="in-action-section")
        assert html =~ ~s(data-testid="features-section")
        assert html =~ ~s(/images/catalog/#{slug}/)
      end

      # The retro-filled apps plus umami and docmost (both full parity
      # as of this pass): the honest hero renders their curated slots.
      for slug <- seeded do
        html = html_response(get(conn, ~p"/catalog/#{slug}"), 200)

        assert html =~ "Worth knowing"
        assert html =~ "An alternative to"
      end

      # Kavita is the file-access flagship; Pocket ID declares no OIDC
      # consumer surface of its own (it is the provider).
      kavita = html_response(get(conn, ~p"/catalog/kavita"), 200)
      assert kavita =~ "Move files in over WebDAV"
      assert kavita =~ ~s(data-testid="fact-file-access")
      assert kavita =~ "How do I move files in?"
      # #679: the layout caveat renders (this tail is unique to the
      # caveat bullet — the guidance and the FAQ answer phrase it
      # differently).
      assert kavita =~ "never appear in scans"

      pocket_id = html_response(get(conn, ~p"/catalog/pocket-id"), 200)
      refute pocket_id =~ ~s(data-testid="check-sso")
      refute pocket_id =~ ~s(data-testid="fact-sso")
      refute pocket_id =~ "Can I sign in with my Pocket ID?"

      # Vaultwarden wires SSO through the #597 recipe.
      vaultwarden = html_response(get(conn, ~p"/catalog/vaultwarden"), 200)
      assert vaultwarden =~ "Sign in with your Pocket ID"
      assert vaultwarden =~ "Can I sign in with my Pocket ID?"
      assert vaultwarden =~ ~s(href="/docs/guides/sso")

      # Vikunja (#610): the second recipe consumer — the badge reads
      # the recipe's presence, pkce off or on.
      vikunja = html_response(get(conn, ~p"/catalog/vikunja"), 200)
      assert vikunja =~ "Sign in with your Pocket ID"
      assert vikunja =~ "Can I sign in with my Pocket ID?"
      assert vikunja =~ ~s(data-testid="check-sso")
      assert vikunja =~ ~s(data-testid="fact-sso")

      # Forgejo's setup answer is its first-run guidance, and its
      # replace row carries the seeded alternatives.
      forgejo = html_response(get(conn, ~p"/catalog/forgejo"), 200)
      assert forgejo =~ "Open the instance URL and register."
      assert forgejo =~ "What does Forgejo replace?"
      assert forgejo =~ "An alternative to GitHub and GitLab."
    end

    # #611 S5: the structured data is derived per seeded app too. Both
    # payloads decode on every catalog page, and the FAQPage mirrors the
    # rendered questions AND answers in order — Docmost and Umami
    # included by derivation, never a hardcoded list.
    test "every seeded app emits decodable app and FAQ JSON-LD", %{conn: conn} do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      seeded =
        for entry <- CatalogData.entries(),
            app <- entry.apps do
          app.slug
        end

      assert "docmost" in seeded
      assert "umami" in seeded

      for slug <- seeded do
        html = html_response(get(conn, ~p"/catalog/#{slug}"), 200)

        assert [_app_match, app_encoded] = Regex.run(~r/id="ld-json-app">(.*?)<\/script>/s, html)
        assert [_faq_match, faq_encoded] = Regex.run(~r/id="ld-json-faq">(.*?)<\/script>/s, html)

        app_data = Jason.decode!(app_encoded)
        assert app_data["@type"] == "SoftwareApplication"
        assert app_data["url"] == "https://fluxvale.com/catalog/#{slug}"

        faq_data = Jason.decode!(faq_encoded)
        assert faq_data["@type"] == "FAQPage"
        assert is_list(faq_data["mainEntity"])
        assert faq_data["mainEntity"] != []

        # The mirror, not just non-emptiness: the JSON names and answers
        # are the rendered rows, same order, escaped the same way.
        names = Enum.map(faq_data["mainEntity"], & &1["name"])
        answers = Enum.map(faq_data["mainEntity"], & &1["acceptedAnswer"]["text"])

        assert Enum.map(names, &html_escape/1) == visible_faq_questions(html)
        assert Enum.map(answers, &html_escape/1) == visible_faq_answers(html)
      end
    end

    test "meta: branded title, description, canonical, and the JSON-LD payload", %{conn: conn} do
      app = catalog_app!()

      html =
        conn
        |> get(~p"/catalog/#{app.slug}")
        |> html_response(200)

      # #611 plan §9: the title matches the H1 and the search intent.
      assert [_match, title] = Regex.run(~r{<title[^>]*>(.*)</title>}s, html)
      assert title == "#{app.name} hosting · FluxVale"
      refute title =~ "Phoenix"
      assert html =~ ~s(name="description" content="#{app.tagline}")
      assert html =~ ~s(rel="canonical" href="https://fluxvale.com/catalog/#{app.slug}")

      # No screenshots: the share card is the default (#962), with the
      # page description as its alt.
      assert html =~
               ~s(property="og:image" content="https://fluxvale.com/images/og-default.png">)

      assert html =~ ~s(property="og:image:width" content="1200">)
      assert html =~ ~s(property="og:image:height" content="630">)
      assert html =~ ~s(property="og:image:alt" content="#{app.tagline}")

      assert [_match, encoded] = Regex.run(~r/id="ld-json-app">(.*?)<\/script>/s, html)
      data = Jason.decode!(encoded)

      assert data["@context"] == "https://schema.org"
      assert data["@type"] == "SoftwareApplication"
      assert data["name"] == app.name
      # No authored description, so the ladder falls to the tagline.
      assert data["description"] == app.tagline
      assert data["url"] == "https://fluxvale.com/catalog/#{app.slug}"
      assert data["operatingSystem"] == "Web"

      # S5: the versionless, curation-less app omits every optional key
      # outright — a null or empty value would be an ungrounded claim.
      refute Map.has_key?(data, "offers")
      refute Map.has_key?(data, "screenshot")
      refute Map.has_key?(data, "featureList")
    end

    # #611 S5 (plan §9): the optional keys appear only when the page
    # grounds them — the offer off the pricing card's rate seam, the
    # screenshots as absolute URLs, the features as titles.
    test "the SoftwareApplication JSON-LD carries the offer, screenshots, and feature list", %{
      conn: conn
    } do
      version = InstanceFixtures.app_version!(monthly_cents: 335)
      app_row = Ash.load!(version, [app: :category], authorize?: false).app

      app =
        App.update!(
          app_row,
          %{
            description:
              "A git forge with issues and pull requests.\n\nSecond paragraph, not for the snippet.",
            screenshots: [
              %{
                src: "/images/catalog/#{app_row.slug}/repository-list.webp",
                alt: "The repository list inside a running instance"
              },
              %{src: "/images/catalog/#{app_row.slug}/settings.webp", alt: "The settings page"}
            ],
            features: [
              %{
                icon: "hero-archive-box",
                title: "Repositories",
                body: "Host your git repositories with mirrors and protected tags."
              },
              %{
                icon: "hero-arrow-path",
                title: "Pull requests",
                body: "Review changes line by line and merge them when ready."
              }
            ]
          },
          authorize?: false
        )

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert [_match, encoded] = Regex.run(~r/id="ld-json-app">(.*?)<\/script>/s, html)
      data = Jason.decode!(encoded)

      # First paragraph only (blank-line split, trimmed): the snippet a
      # crawler quotes is the hero's lead prose.
      assert data["description"] == "A git forge with issues and pull requests."

      # The offer equals the pricing card's figure: version_rates on the
      # newest version, priced once. The card's mono rate is the figure
      # alone inside its own element — scoped so the FAQ cost answer
      # (the same figure mid-sentence) cannot satisfy the tie.
      loaded = Ash.load!(version, :recommended_size, authorize?: false)
      rates = Pricing.version_rates(loaded)
      assert rates.monthly_cents == 335

      card_rate = "#{Pricing.format_usd(rates.monthly_cents)}/mo"

      # Uniqueness, not just presence: the pricing card's rate <p> is
      # the one and only element whose whole text is the bare figure.
      assert length(Regex.scan(~r{>\s*#{Regex.escape(card_rate)}\s*<}, html)) == 1

      assert data["offers"]["@type"] == "Offer"
      assert data["offers"]["price"] == "3.35"
      assert data["offers"]["priceCurrency"] == "USD"

      # Absolute canonical URLs — the page-relative src is page-only.
      assert data["screenshot"] == [
               "https://fluxvale.com/images/catalog/#{app.slug}/repository-list.webp",
               "https://fluxvale.com/images/catalog/#{app.slug}/settings.webp"
             ]

      # Titles only: icons and bodies are page furniture.
      assert data["featureList"] == ["Repositories", "Pull requests"]
    end

    # The ladder's last rung: no description AND no tagline still ships
    # a string — the catalog default — never a JSON null.
    test "a description-less, tagline-less app falls back to the catalog description", %{
      conn: conn
    } do
      app_row = catalog_app!()

      app = App.update!(app_row, %{description: nil, tagline: nil}, authorize?: false)

      assert is_nil(app.description)
      assert is_nil(app.tagline)

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert [_match, encoded] = Regex.run(~r/id="ld-json-app">(.*?)<\/script>/s, html)
      data = Jason.decode!(encoded)

      assert data["description"] ==
               "A curated catalog of open source apps, ready to run in minutes."
    end

    # A whitespace-only description is the nil rung, not a paragraph:
    # the ladder falls to the tagline instead of shipping "".
    test "a whitespace-only description falls back to the tagline", %{conn: conn} do
      app_row = catalog_app!()

      App.update!(app_row, %{description: "  \n\n  "}, authorize?: false)

      html = html_response(get(conn, ~p"/catalog/#{app_row.slug}"), 200)

      assert [_match, encoded] = Regex.run(~r/id="ld-json-app">(.*?)<\/script>/s, html)
      data = Jason.decode!(encoded)

      assert data["description"] == app_row.tagline
    end

    # CRLF-authored descriptions (textarea input normalizes to \r\n)
    # split on their blank lines the same way LF seed YAML does — the
    # markup quotes the first paragraph, not the whole text with CRs
    # riding along.
    test "a CRLF description still yields its first paragraph", %{conn: conn} do
      version = InstanceFixtures.app_version!()
      app_row = Ash.load!(version, :app, authorize?: false).app

      App.update!(
        app_row,
        %{description: "First paragraph.\r\n\r\nSecond paragraph, CRLF."},
        authorize?: false
      )

      html = html_response(get(conn, ~p"/catalog/#{app_row.slug}"), 200)

      assert [_match, encoded] = Regex.run(~r/id="ld-json-app">(.*?)<\/script>/s, html)
      data = Jason.decode!(encoded)

      assert data["description"] == "First paragraph."
    end

    # The over-split hazard the blank-line split invites: a wrapped
    # single paragraph (one newline, no blank line) stays whole — the
    # description is not line-split.
    test "a wrapped single paragraph stays whole", %{conn: conn} do
      version = InstanceFixtures.app_version!()
      app_row = Ash.load!(version, :app, authorize?: false).app

      App.update!(
        app_row,
        %{description: "First line of one paragraph.\nSecond line of the same paragraph."},
        authorize?: false
      )

      html = html_response(get(conn, ~p"/catalog/#{app_row.slug}"), 200)

      assert [_match, encoded] = Regex.run(~r/id="ld-json-app">(.*?)<\/script>/s, html)
      data = Jason.decode!(encoded)

      assert data["description"] ==
               "First line of one paragraph.\nSecond line of the same paragraph."
    end

    # #611 S5 (plan §9): the FAQPage mirrors the FAQ the page renders —
    # same items, same order, links and open-state left out. The
    # comparison runs against the visible <summary> text extracted from
    # the HTML, so markup and page cannot drift apart silently.
    test "the FAQPage JSON-LD equals the visible FAQ questions in order", %{conn: conn} do
      version =
        InstanceFixtures.app_version!(
          first_run: %{
            pattern: :first_registered_user_admin,
            env: %{},
            forbidden_env: [],
            guidance: "Open the URL and register the first account."
          },
          oidc_callback_path: "/signin-oidc"
        )

      app_row = Ash.load!(version, [app: :category], authorize?: false).app

      app =
        App.update!(
          app_row,
          %{
            alternatives: ["GitHub", "GitLab"],
            faq: [
              %{
                # The & exercises the entity arm: HEEx escapes the
                # question text, so the comparison must escape the same
                # way or equality fails on correct output.
                question: "Does SSO & WebDAV work together?",
                answer: "Yes. Both ride the instance page after deploy."
              }
            ]
          },
          authorize?: false
        )

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert [_match, encoded] = Regex.run(~r/id="ld-json-faq">(.*?)<\/script>/s, html)
      data = Jason.decode!(encoded)

      assert data["@context"] == "https://schema.org"
      assert data["@type"] == "FAQPage"

      # The FAQ rows are the page's only <summary> elements — scan them
      # in document order and demand the markup matches exactly, with
      # the JSON names escaped the same way the page escaped them. The
      # /s keeps a newline inside an authored question capturable.
      visible = visible_faq_questions(html)

      names = Enum.map(data["mainEntity"], & &1["name"])
      escaped_names = Enum.map(names, &html_escape/1)
      assert escaped_names == visible

      # The pairing too: each question's answer is the row under it, so
      # a mispaired map cannot pass on names alone.
      answers = Enum.map(data["mainEntity"], & &1["acceptedAnswer"]["text"])

      assert Enum.map(answers, &html_escape/1) == visible_faq_answers(html)

      # The rendered shape: setup column (guidance + the OIDC row), about
      # column with the replace row, the app FAQ appended exactly once.
      assert List.first(names) == "How do I set up #{app.name}?"
      assert "Can I sign in with my Pocket ID?" in names

      # D11's open answer is markup, not a page-only fact.
      assert "Who owns the data I keep on FluxVale?" in names

      assert Enum.count(names, &(&1 == "Does SSO & WebDAV work together?")) == 1

      # Every question carries its answer as text.
      for entity <- data["mainEntity"] do
        assert entity["@type"] == "Question"
        assert entity["acceptedAnswer"]["@type"] == "Answer"
        assert is_binary(entity["acceptedAnswer"]["text"])
        assert entity["acceptedAnswer"]["text"] != ""
      end

      ownership =
        Enum.find(data["mainEntity"], &(&1["name"] == "Who owns the data I keep on FluxVale?"))

      assert ownership["acceptedAnswer"]["text"] =~ "The platform takes no copies."
    end

    # A bare app (no versions, no curated content, no declarations)
    # still ships the full platform FAQ set — the generated floor
    # renders, so the markup never goes empty. Eight questions: five
    # setup rows plus the three always-present about rows.
    test "a bare app ships a non-empty FAQPage from the platform constants", %{conn: conn} do
      app = catalog_app!()

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      assert [_match, encoded] = Regex.run(~r/id="ld-json-faq">(.*?)<\/script>/s, html)
      data = Jason.decode!(encoded)

      assert data["@type"] == "FAQPage"
      assert length(data["mainEntity"]) == 8

      assert Enum.map(data["mainEntity"], & &1["name"]) == [
               "How do I set up #{app.name}?",
               "Do I need my own server or Docker?",
               "What does #{app.name} cost?",
               "Does it stop when nobody uses it?",
               "How do I back it up?",
               "Who owns the data I keep on FluxVale?",
               "Can I export my data and leave?",
               "Which region does it run in?"
             ]
    end

    # The S5 breakout guard, both blocks: app-authored text (the
    # description, FAQ answers) lands in JSON-LD — :html_safe encoding
    # must keep a hostile </script> inside the JSON string, so neither
    # script block ends early and both payloads still decode.
    test "a </script> in app data cannot break out of either JSON-LD block", %{conn: conn} do
      version = InstanceFixtures.app_version!()
      app_row = Ash.load!(version, [app: :category], authorize?: false).app

      hostile = "</script><script>alert(1)</script>"

      App.update!(
        app_row,
        %{
          description: "First paragraph #{hostile} inside.\n\nSecond paragraph.",
          faq: [
            %{
              question: "Is the markup safe?",
              answer: "Yes. The answer text #{hostile} stays inside the block."
            }
          ]
        },
        authorize?: false
      )

      html = html_response(get(conn, ~p"/catalog/#{app_row.slug}"), 200)

      assert [_app_match, app_encoded] = Regex.run(~r/id="ld-json-app">(.*?)<\/script>/s, html)
      assert [_faq_match, faq_encoded] = Regex.run(~r/id="ld-json-faq">(.*?)<\/script>/s, html)

      # The invariant, not Jason's spelling: no literal "<" rides inside
      # either payload, so no tag — let alone </script> — can start. The
      # decode assertions below prove the text still round-trips as data.
      refute app_encoded =~ "<"
      refute faq_encoded =~ "<"

      # Both payloads decode, and the hostile text round-trips as data.
      app_data = Jason.decode!(app_encoded)
      faq_data = Jason.decode!(faq_encoded)

      assert app_data["description"] == "First paragraph #{hostile} inside."

      safe = Enum.find(faq_data["mainEntity"], &(&1["name"] == "Is the markup safe?"))
      assert safe["acceptedAnswer"]["text"] =~ hostile
    end

    # #962: the app page's BreadcrumbList mirrors the visible crumb the
    # page renders above the hero (the grounding convention: the markup
    # and the visible crumb cannot drift) — Home > App catalog > the
    # app, absolute URLs, the app the current page.
    test "the app page renders the visible crumb and its BreadcrumbList", %{conn: conn} do
      app = catalog_app!()

      html = html_response(get(conn, ~p"/catalog/#{app.slug}"), 200)

      # The visible crumb: Home / App catalog / the app name — the name
      # is the current page, so it is text, not a link.
      crumb =
        html
        |> String.split(~s(class="docs-crumb))
        |> List.last()
        |> String.split("</p>")
        |> List.first()

      assert crumb =~ ~s(href="/")
      assert crumb =~ "Home"
      assert crumb =~ ~s(href="/catalog")
      assert crumb =~ "App catalog"
      assert crumb =~ app.name

      assert [_match, encoded] =
               Regex.run(~r/id="ld-json-app-breadcrumb">(.*?)<\/script>/s, html)

      data = Jason.decode!(encoded)

      assert data["@context"] == "https://schema.org"
      assert data["@type"] == "BreadcrumbList"

      # Pins — the app name is a remote call, patterns take literals.
      app_name = app.name
      app_item = "https://fluxvale.com/catalog/#{app.slug}"

      assert [
               %{"position" => 1, "name" => "Home", "item" => "https://fluxvale.com/"},
               %{
                 "position" => 2,
                 "name" => "App catalog",
                 "item" => "https://fluxvale.com/catalog"
               },
               %{"position" => 3, "name" => ^app_name, "item" => ^app_item}
             ] = data["itemListElement"]
    end

    test "an unknown slug is a real 404 — crawlers get the truth", %{conn: conn} do
      # The endpoint rescues NoRouteError and renders the error view —
      # the crawler-visible fact is the 404 status itself.
      conn = get(conn, ~p"/catalog/nope")

      assert conn.status == 404
      assert html_response(conn, 404) =~ "Not Found"
    end
  end
end
