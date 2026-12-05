defmodule FluxValeWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """

  use FluxValeWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates("layouts/*")

  # The chrome's sign-in links build through the shared return-path
  # guard (#462)
  alias FluxValeWeb.ReturnPath

  # The user menu's Admin row (#551) rides the door's own predicate —
  # plug, on_mount, and menu all answer one module, so the gate cannot
  # fork (see FluxVale.Checks.ActorIsPlatformAdmin).
  alias FluxVale.Checks.ActorIsPlatformAdmin

  # Shared chrome pieces (header shell, footer) live here as private
  # components so `app/1` and `public/1` render the same frame — the
  # design system's single nav bar (#178). The public footer is the
  # one exception to private: the landing renders its own frame (no
  # `public/1`), so `public_footer/1` is public and both callers
  # render the same definition (#881).

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash} personal_org_id={@personal_org_id} username={@username}>
        <h1>Content</h1>
      </Layouts.app>

  """

  attr(:flash, :map, required: true, doc: "the map of flash messages")

  # Set only by UserAuth's on_mount — the sole resolver of the session
  # into an actor (nil everywhere else, sign-in included).
  attr(:current_user, :map, default: nil)

  # Set only by OrgNav's on_mount — the actor's memberships with the
  # org loaded, the org switcher's rows (#276), plus the two facts the
  # personal row needs: the owned org's id and the handle that labels
  # it. Required: every app/1 caller states them explicitly — the
  # authenticated surfaces pass OrgNav's assigns through, the anonymous
  # sign-in shell passes nils — so a dropped assign fails the compile
  # instead of silently blanking the personal row (#285 T6 review).
  attr(:actor_orgs, :list, default: [])
  attr(:personal_org_id, :string, required: true)
  attr(:username, :string, required: true)

  # The active org context (nil = personal) — the closed switcher names
  # it. The org-scoped surfaces pass it; the org billing view (#276) is
  # the first caller.
  attr(:current_org, :map, default: nil)

  # #462: the sign-in return path — the anonymous chrome's sign-in
  # links carry it so the visitor lands back on the page they read.
  # The public SSR templates pass MaybeResolveUser's :return_to assign
  # through; authenticated callers have no anonymous chrome and pass
  # nothing (nil renders the plain links, byte-identical).
  attr(:return_to, :string, default: nil)

  # The chrome's active-nav section — `:catalog` / `:instances` /
  # `:billing` / nil, assigned by NavSection's on_mount on every
  # authenticated socket and passed through by the callers the same way
  # OrgNav's assigns ride (sign-in, outside the live_session, passes
  # nothing and marks nothing).
  attr(:nav_section, :atom, default: nil)

  # Band-capable main: renders main unbounded (no max-width, no
  # padding) so a page can lay out full-bleed `.appgram` bands under
  # the sticky header. Default false — every existing caller renders
  # byte-identical to the bounded main. A bare page owns ALL of main's
  # rhythm: `py-10` goes with the rest, so vertical spacing above,
  # between, and below sections is the page's to place.
  attr(:bare, :boolean, default: false)

  # Console-wide chrome (#593): the header row renders unbounded (no
  # max-w-5xl, no centering), so the logo anchors at the viewport
  # gutter above a flush-left console. Pairs with `bare` + the
  # `appgram console` root — the admin surfaces are the lane; every
  # other caller renders byte-identical.
  attr(:wide, :boolean, default: false)

  slot(:inner_block, required: true)

  def app(assigns) do
    ~H"""
    <%!-- ADR-0049: the in-app PostHog hook rides the signed-in chrome only — the public surface is Umami's (SiteAnalytics), emails carry no client. --%>
    <FluxValeWeb.AppAnalytics.app_analytics current_user={@current_user} />
    <.chrome
      flash={@flash}
      current_user={@current_user}
      actor_orgs={@actor_orgs}
      personal_org_id={@personal_org_id}
      username={@username}
      current_org={@current_org}
      nav_section={@nav_section}
      bare={@bare}
      wide={@wide}
      apps={true}
      return_to={@return_to}
    >
      {render_slot(@inner_block)}
    </.chrome>
    """
  end

  @doc """
  Public chrome for the SEO surfaces (#164): logo, Apps, sign-in — or
  the user menu when `MaybeResolveUser` resolved them display-only
  (#205). Mirrors `app/1`'s markup; anonymous visitors have no app
  surface links (Catalog/Instances) to show.
  """

  attr(:flash, :map, required: true, doc: "the map of flash messages")

  attr(:current_user, :map, default: nil)

  # #462: the public SSR templates pass MaybeResolveUser's :return_to
  # through — the anonymous chrome's sign-in links return the visitor
  # to the page they were on.
  attr(:return_to, :string, default: nil)

  slot(:inner_block, required: true)

  def public(assigns) do
    ~H"""
    <%!-- #576: the env-driven analytics tracker rides every public
    page (rendered only when an operator configured both env halves —
    see FluxValeWeb.SiteAnalytics). --%>
    <FluxValeWeb.SiteAnalytics.site_analytics />
    <.chrome
      flash={@flash}
      current_user={@current_user}
      apps={false}
      return_to={@return_to}
    >
      {render_slot(@inner_block)}
    </.chrome>
    """
  end

  @doc """
  The one public footer (#881): the #810 link-columns shape — brand
  block beside three labeled columns — defined exactly once and
  rendered by every unauthenticated surface. The public chrome renders
  it unconditionally (`public/1`); the landing renders it inside its
  own frame (`home.html.heex`). Session-aware cells: the Product
  column swaps Sign in for Dashboard, the Agents link points at the
  signed-in settings, and Sign in carries the #462 return path. The
  auth chrome (`auth/1`) is the one deliberate exception — see its doc.
  """
  attr(:current_user, :map, default: nil)
  attr(:return_to, :string, default: nil)

  def public_footer(assigns) do
    ~H"""
    <footer class="foot border-t border-line">
      <div class="foot-in">
        <span class="foot-brand">
          <a href={~p"/"} aria-label="FluxVale" class="flex items-center gap-2.5">
            <img
              src={~p"/images/mark.svg"}
              width="22"
              height="22"
              alt=""
              aria-hidden="true"
              class="dark:hidden"
            />
            <img
              src={~p"/images/mark-dark.svg"}
              width="22"
              height="22"
              alt=""
              aria-hidden="true"
              class="hidden dark:block"
            />
          </a>
          <span>{gettext("© %{year} FluxVale", year: Date.utc_today().year)}</span>
        </span>
        <nav aria-label={gettext("Footer")} class="foot-nav">
          <%!-- Grouped by what the link is for: the product surfaces, the
          material that explains them, and the policies. Headings are the
          only new copy; the links keep their existing targets and labels. --%>
          <div class="foot-col">
            <h2 class="foot-heading">{gettext("Product")}</h2>
            <ul class="foot-links">
              <li><a href="/catalog">{gettext("Apps")}</a></li>
              <li><a href="/pricing">{gettext("Pricing")}</a></li>
              <li :if={is_nil(@current_user)}>
                <a href={ReturnPath.sign_in_path(@return_to)}>{gettext("Sign in")}</a>
              </li>
              <li :if={@current_user}>
                <a href={~p"/"}>{gettext("Dashboard")}</a>
              </li>
            </ul>
          </div>
          <div class="foot-col">
            <h2 class="foot-heading">{gettext("Resources")}</h2>
            <ul class="foot-links">
              <li>
                <a href={if is_nil(@current_user), do: "/docs/agents", else: "/settings/agents"}>
                  {gettext("Agents")}
                </a>
              </li>
              <%!-- #993 (ADR-0044 Am. 2): the docs ride the Resources
              column since the guide's move into the docs. --%>
              <li><a href={~p"/docs"} data-testid="footer-docs">{gettext("Docs")}</a></li>
              <%!-- #992: the comparison pages ride the Resources
              column beside Docs — the footer link the comparison
              pages plan calls for. --%>
              <li><a href={~p"/compare"} data-testid="footer-compare">{gettext("Compare")}</a></li>
              <%!-- #980: the hand-written roadmap rides the Resources
              column beside Docs — the page is discoverable from every
              page. --%>
              <li><a href="/roadmap" data-testid="footer-roadmap">{gettext("Roadmap")}</a></li>
              <li><a href="/blog">{gettext("Blog")}</a></li>
            </ul>
          </div>
          <div class="foot-col">
            <h2 class="foot-heading">{gettext("Legal")}</h2>
            <ul class="foot-links">
              <li>
                <a href={~p"/policies/terms"} data-testid="footer-terms">{gettext("Terms")}</a>
              </li>
              <li>
                <a href={~p"/policies/acceptable-use"} data-testid="footer-acceptable-use">
                  {gettext("Acceptable use")}
                </a>
              </li>
              <li>
                <a href={~p"/policies/privacy"} data-testid="footer-privacy">{gettext("Privacy")}</a>
              </li>
            </ul>
          </div>
        </nav>
      </div>
    </footer>
    """
  end

  @doc """
  Minimal chrome for the auth surface (#409): the FluxVale mark above
  the content and nothing else — no nav, no footer, no user menu. The
  auth flow communicates through flashes, so the flash group stays in
  the layout like every other frame.
  """

  attr(:flash, :map, required: true, doc: "the map of flash messages")

  slot(:inner_block, required: true)

  def auth(assigns) do
    ~H"""
    <main class="flex flex-1 flex-col items-center justify-center px-4 py-12">
      <div class="w-full max-w-sm">
        <%!-- The quiet corner: the surface's one brand element — the
        theme-correct mark pair linking home, the landing footer's
        pattern at the chrome mark's 26px. The link's aria-label
        carries the name, both imgs are decorative. --%>
        <.link href={~p"/"} class="mx-auto mb-8 flex w-fit items-center" aria-label="FluxVale">
          <img
            src={~p"/images/mark.svg"}
            width="26"
            height="26"
            alt=""
            aria-hidden="true"
            class="dark:hidden"
          />
          <img
            src={~p"/images/mark-dark.svg"}
            width="26"
            height="26"
            alt=""
            aria-hidden="true"
            class="hidden dark:block"
          />
        </.link>
        {render_slot(@inner_block)}
      </div>
    </main>

    <.flash_group flash={@flash} />
    """
  end

  attr(:flash, :map, required: true)
  attr(:current_user, :map, default: nil)
  attr(:actor_orgs, :list, default: [])
  attr(:personal_org_id, :string, default: nil)
  attr(:username, :string, default: nil)
  attr(:current_org, :map, default: nil)
  attr(:nav_section, :atom, default: nil, doc: "the active nav section (see app/1)")
  attr(:bare, :boolean, default: false, doc: "render main unbounded (see app/1)")
  attr(:wide, :boolean, default: false, doc: "render the header row unbounded (see app/1)")
  attr(:apps, :boolean, default: false, doc: "show the app-surface links (authenticated chrome)")

  # #462: the sign-in return path (see app/1) — nil renders the plain
  # links, byte-identical to before.
  attr(:return_to, :string, default: nil)
  slot(:inner_block, required: true)

  defp chrome(assigns) do
    ~H"""
    <%!-- Border-first depth (#277 T3): a hairline edge over a
    translucent surface — never a heavy shadow. In dark, elevation
    collapses to transparent by design, so the border lifts to
    --line-strong and carries the depth. wide (#593): the console
    lane drops the header row's centered 64rem measure — the row
    spans the viewport at the same gutter the console's own wraps sit
    on, so the logo anchors above the sidebar. The default keeps the
    marketing-era measure every other chrome caller renders. --%>
    <header class="sticky top-0 z-40 border-b border-line bg-canvas/80 backdrop-blur dark:border-line-strong">
      <div class={
        if(@wide,
          do: "flex h-14 items-center justify-between gap-4 px-4 sm:px-6 lg:px-8",
          else: "mx-auto flex h-14 max-w-5xl items-center justify-between gap-4 px-4 sm:px-6 lg:px-8"
        )
      }>
        <%!-- min-w-0: the cluster is a flex child that must be allowed to
        shrink — without it the switcher label's intrinsic width puts the
        header into horizontal scroll (280-336px and 640-642px bands, and
        any real current_org name, #276 review). The shrink is safe only
        because the switcher pill carries no text below lg (see
        org_switcher: at sm the label occluded the first nav link in the
        640-712px band); above lg the label truncates instead. --%>
        <div class="flex min-w-0 items-center gap-6">
          <%!-- The link's aria-label carries the name — both imgs are
          decorative and the wordmark yields below 300px (T7), so no
          child of this link can be relied on to name it in every
          theme at every width. --%>
          <.link href="/" class="flex w-fit items-center gap-2" aria-label="FluxVale">
            <img
              src={~p"/images/mark.svg"}
              width="26"
              height="26"
              alt=""
              aria-hidden="true"
              class="dark:hidden"
            />
            <img
              src={~p"/images/mark-dark.svg"}
              width="26"
              height="26"
              alt=""
              aria-hidden="true"
              class="hidden dark:block"
            />
            <%!-- Wordmark yields below 300px (T7): the anonymous nav
            cluster (theme trio + Sign in button) is a rigid ~186px, so
            at ≤280 the wordmark rode under the toggle (27px overlap;
            the scrollWidth absorbs it because this side carries
            min-w-0). --%>
            <span class="hidden min-[300px]:inline text-sm font-semibold tracking-tight text-ink">
              FluxVale
            </span>
          </.link>
          <%!-- #276: the org switcher rides the app chrome only, for a
          signed-in actor, beside the logo left of the nav links. --%>
          <.org_switcher
            :if={@apps and not is_nil(@current_user)}
            orgs={@actor_orgs}
            personal_org_id={@personal_org_id}
            username={@username}
            current_org={@current_org}
          />
        </div>
        <nav aria-label="Primary">
          <ul class="flex items-center gap-1">
            <li :if={@apps} class="hidden sm:block">
              <.nav_link navigate={~p"/apps"} active={@nav_section == :catalog}>Catalog</.nav_link>
            </li>
            <li :if={@apps} class="hidden sm:block">
              <.nav_link navigate={~p"/instances"} active={@nav_section == :instances}>
                Instances
              </.nav_link>
            </li>
            <%!-- #467: Feedback takes Pricing's seat — Pricing is
            marketing, not product chrome (#551 retires the menu row
            too; the public chrome's header and footer carry Pricing).
            No nav_section: not a working section, so the link stays
            quiet. Below sm the user menu's folded row carries it.
            #980: the board is retired — the link points at GitHub
            Discussions now (ADR-00055). #991: the link opens
            Discussions in a new tab. --%>
            <li :if={@apps} class="hidden sm:block">
              <.nav_link
                href={FluxValeWeb.Discussions.url()}
                target="_blank"
                rel="noopener"
              >
                Feedback
              </.nav_link>
            </li>
            <%!-- #396: Pricing rides the public nav beside Apps at sm and
            up — the anonymous cluster is width-tuned to the mill
            (#277 T7), so below sm the link hides and the footer (on
            every public page) carries it instead. Apps keeps its
            always-visible rendering. --%>
            <li :if={not @apps}>
              <.nav_link navigate={~p"/catalog"}>Apps</.nav_link>
            </li>
            <li :if={not @apps} class="hidden sm:block">
              <.nav_link navigate={~p"/pricing"}>Pricing</.nav_link>
            </li>
            <%!-- #412 T4: Feedback rides beside Pricing — hidden below sm
            (the anonymous cluster is width-tuned to the mill, #277 T7).
            #980: the board is retired — the link points at GitHub
            Discussions now (ADR-00055). #991: the link opens
            Discussions in a new tab. --%>
            <li :if={not @apps} class="hidden sm:block">
              <.nav_link
                href={FluxValeWeb.Discussions.url()}
                target="_blank"
                rel="noopener"
              >
                Feedback
              </.nav_link>
            </li>
            <li><.theme_toggle /></li>
            <%!-- #205: the signed-in chrome is the user menu — the same
            component on app and public chrome; it retires both the
            plain email + sign-out text and the signed-in "Sign in"
            bug (the button now renders only for anonymous visitors).
            app_links folds the header's surface links into the menu
            below sm (#255): the row (logo + links + theme + menu)
            overflows 375px by 133px otherwise, dropdown closed. --%>
            <li :if={@current_user} class="ml-2">
              <%!-- #285 T4: the menu carries the handle + the PRIMARY
              address (post-#287 a nil primary is data drift — every
              account is born with its verified-primary row; no
              fallback remains). #319: nav_section rides along so the
              menu rows can mark the section active — the below-sm
              folded rows, and Billing's every-width row since its
              header link retired (#467). #551: the Admin row rides the
              same feed — the door's own predicate over current_user
              (nil-safe), so an anonymous render derives no row. --%>
              <.user_menu
                username={@current_user.username}
                email={@current_user.primary_email}
                app_links={@apps}
                nav_section={@nav_section}
                platform_admin={ActorIsPlatformAdmin.platform_admin?(@current_user)}
              />
            </li>
            <li :if={is_nil(@current_user)} class="ml-1">
              <%!-- #462: the return path rides along when the caller
              knows the page (the public SSR templates) — anonymous
              sign-in lands back where the visitor was reading. --%>
              <.button navigate={ReturnPath.sign_in_path(@return_to)} size="sm">
                Sign in
                <%!-- decorative arrow (T7): hidden below sm — the ≤280
                anonymous header buys 12px where the cluster is tightest. --%>
                <span aria-hidden="true" class="hidden sm:inline">&rarr;</span>
              </.button>
            </li>
          </ul>
        </nav>
      </div>
    </header>

    <%!-- bare: the band-capable lane (app-wide grammar) — main renders
    unbounded and the page wraps its own content in .appgram .wrap /
    .band. The default is the historical bounded main, byte-identical.
    --%>
    <main class={
      if(@bare, do: "flex-1", else: "mx-auto w-full max-w-5xl flex-1 px-4 py-10 sm:px-6 lg:px-8")
    }>
      {render_slot(@inner_block)}
    </main>

    <%!-- #881: the one public footer rides the public chrome —
    `not @apps` IS the public chrome (chrome/1's only callers are
    app/1 and public/1), so every Layouts.public surface renders it
    structurally, never opt-in. The authenticated app chrome renders
    none: working pages, not marketing. --%>
    <.public_footer :if={not @apps} current_user={@current_user} return_to={@return_to} />

    <.flash_group flash={@flash} />
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr(:flash, :map, required: true, doc: "the map of flash messages")
  attr(:id, :string, default: "flash-group", doc: "the optional id of flash container")

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={
          show(".phx-client-error #client-error")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={
          show(".phx-server-error #server-error")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div
      class="flex items-center gap-0.5 rounded-full border border-line bg-panel p-0.5"
      role="group"
      aria-label={gettext("Theme")}
    >
      <button
        class={
          [
            "grid size-7 cursor-pointer place-items-center rounded-full text-ink-subtle outline-offset-2 outline-focus focus-visible:outline-2 transition-colors hover:text-ink-muted",
            # system is active while the source attr says system
            "[[data-theme-source=system]_&]:bg-panel-raised [[data-theme-source=system]_&]:text-ink"
          ]
        }
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
        aria-label={gettext("Follow system theme")}
      >
        <.icon name="hero-computer-desktop-micro" class="size-4" />
      </button>

      <button
        class={
          [
            "grid size-7 cursor-pointer place-items-center rounded-full text-ink-subtle outline-offset-2 outline-focus focus-visible:outline-2 transition-colors hover:text-ink-muted",
            # explicit picks: data-theme is always set; exclude system mode
            "[[data-theme=light]:not([data-theme-source=system])_&]:bg-panel-raised [[data-theme=light]:not([data-theme-source=system])_&]:text-ink"
          ]
        }
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
        aria-label={gettext("Light theme")}
      >
        <.icon name="hero-sun-micro" class="size-4" />
      </button>

      <button
        class={[
          "grid size-7 cursor-pointer place-items-center rounded-full text-ink-subtle outline-offset-2 outline-focus focus-visible:outline-2 transition-colors hover:text-ink-muted",
          "[[data-theme=dark]:not([data-theme-source=system])_&]:bg-panel-raised [[data-theme=dark]:not([data-theme-source=system])_&]:text-ink"
        ]}
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
        aria-label={gettext("Dark theme")}
      >
        <.icon name="hero-moon-micro" class="size-4" />
      </button>
    </div>
    """
  end
end
