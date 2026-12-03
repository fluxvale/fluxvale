defmodule FluxValeWeb.PageController do
  use FluxValeWeb, :controller

  # The library-instructed import for controller-rendered LiveViews
  # (Phoenix.LiveView.Controller's docs): the dashboard below is one of
  # the app's two live_render callers (the /pricing calculator is the
  # other, #397).
  import Phoenix.LiveView.Controller

  alias FluxValeWeb.DashboardLive
  alias FluxValeWeb.Seo

  # The landing's card (#962) — declared once, read by the og-images
  # contract test.
  @og_image "/images/og/home.png"

  @doc "The landing card's path — / and /about share it (#962)."
  @spec og_image() :: String.t()
  def og_image, do: @og_image

  # #205: session-aware root, GitHub-style — anonymous `/` renders the
  # landing dead view (unchanged; crawlers never carry a session, so
  # #164's SEO slice is intact), a resolved session swaps in the
  # dashboard LiveView in place: same URL, no redirect hop. The full
  # conn session rides the live_render — the same map the router hands
  # live_session mounts, so the LiveView's on_mount gate resolves the
  # actor exactly like every authenticated surface.
  def home(conn, _params) do
    case conn.assigns.current_user do
      nil -> landing(conn)
      user -> dashboard(conn, user)
    end
  end

  # The landing's signed-in permalink (#205 scope 5): `/about` always
  # renders the marketing page (user-menu chrome when signed in),
  # canonical to `/` — the same self-canonical the landing now carries
  # (the launch SEO audit lean: `/` shipped none, and og:url emits only
  # alongside one) — so both surfaces fold into `/` for crawlers. #551
  # retired the menu's About row: the route stays public (typed URLs)
  # and nothing links it.
  def about(conn, _params), do: landing(conn)

  # :page_title carries the brand because the root layout's <title> swaps
  # its default for this assign — the agent promise alone would drop
  # "FluxVale" from the tab title. :page_description is the SEO hook; the
  # root layout renders it as a meta tag.
  defp landing(conn) do
    conn
    |> assign(:canonical_path, "/")
    |> assign(:og_image_path, @og_image)
    |> assign(
      :page_title,
      gettext("FluxVale, deploy open source apps from the dashboard or an agent")
    )
    |> assign(
      :page_description,
      gettext(
        "Pick an open source app from the catalog and deploy it in minutes. Or hand it to your agent from Claude Code, Cursor, VS Code, or any MCP client. FluxVale keeps it running."
      )
    )
    |> assign(:price_floor_cents, price_floor_cents())
    |> assign(:json_ld, json_ld())
    |> render(:home)
  end

  # #962: the landing's structured data — the one public page that
  # shipped none (the launch SEO audit lean). One @graph, two entities:
  # the Organization (with the brand mark's 512px PNG as its logo) and
  # the WebSite. No `sameAs` (no social profiles exist — never invent)
  # and no `potentialAction` SearchAction (no site search). Assigned in
  # this arm only: the signed-in dashboard arm is not a crawler surface.
  defp json_ld do
    origin = Seo.canonical_origin()

    Jason.encode!(
      %{
        "@context" => "https://schema.org",
        "@graph" => [
          %{
            "@type" => "Organization",
            "name" => "FluxVale",
            "url" => origin,
            "logo" => origin <> "/images/fluxvale-mark-512.png"
          },
          %{"@type" => "WebSite", "name" => "FluxVale", "url" => origin}
        ]
      },
      escape: :html_safe
    )
  end

  # The landing pricing band's floor (#396, #558): the compute-class
  # floor over the public Size read — Pricing.from_price_cents/0,
  # shared with the catalog cards (#398); the band's copy names storage
  # as its own per-GB charge. The landing (the crawler surface) carries
  # a DB dependency by decision — `read!` 500s where the page previously
  # rendered DB-free. Same failure envelope as CatalogController on the
  # same SEO scope. Revisit trigger: if the landing ever must render
  # during a DB outage.
  defp price_floor_cents, do: FluxVale.Pricing.from_price_cents()

  # #831 D1: the gate is this arm, one nudge deep — a nil stamp (the
  # flow never walked) redirects to /onboarding; everything else about
  # the app stays ungated (no on_mount interception, deep links stay
  # reachable). The attribute rides the resolved struct — no extra
  # load. #887: a nil stamp whose signals say done (a live machine
  # credential + a first instance — the agent-first-run shape) renders
  # the dashboard instead, converging the stamp on the way (the
  # predicate module), NEVER redirecting — OnboardingLive's done-arm
  # navigates back here, so a redirect would loop.
  defp dashboard(conn, %{onboarded_at: nil} = user) do
    case FluxVale.Onboarding.converge(user) do
      {true, _done} -> render_dashboard(conn)
      {false, _flow_ahead} -> redirect(conn, to: ~p"/onboarding")
    end
  end

  defp dashboard(conn, _user), do: render_dashboard(conn)

  defp render_dashboard(conn) do
    conn
    |> assign(:page_title, "FluxVale Dashboard")
    |> assign(:page_description, "Your instances, balance, and runway at a glance.")
    |> live_render(DashboardLive, session: get_session(conn))
  end
end
