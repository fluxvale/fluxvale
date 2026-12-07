defmodule FluxValeWeb.PricingControllerTest do
  @moduledoc false
  # Sync: a seed writes shared rows, so it must not overlap another test.

  use FluxValeWeb.ConnCase, async: false

  alias FluxVale.Accounts
  alias FluxVale.Infrastructure.AccessGateway
  alias FluxVale.Pricing
  alias FluxVale.TestSupport.PricingFixtures

  test "GET /pricing renders 200 for an anonymous visitor", %{conn: conn} do
    conn = get(conn, ~p"/pricing")

    assert conn.status == 200
    assert html_response(conn, 200) =~ "Prices follow the resources an app gets"
  end

  # #462: the anonymous funnel entry carries the pricing page back
  # through sign-in — the Get started tour resumes where it left off.
  test "GET /pricing's Get started sign-in link carries the return path", %{conn: conn} do
    conn = get(conn, ~p"/pricing")
    html = html_response(conn, 200)

    assert html =~ ~s(href="/sign-in?return_to=%2Fpricing")
  end

  # #462: the query rides along (MaybeResolveUser's assign) — campaign
  # parameters survive the sign-in round trip like an invitation token.
  test "GET /pricing's chrome links keep the query string in the return path", %{conn: conn} do
    conn = get(conn, "/pricing?utm_source=test")
    html = html_response(conn, 200)

    assert html =~ ~s(href="/sign-in?return_to=%2Fpricing%3Futm_source%3Dtest")
  end

  # #440 + #469: the calculator fills the mount point — the child
  # LiveView's SSR, so crawlers see a formed calculator state: the
  # default small rungs priced through price_allocation (the mount is a
  # working calculator, no app needed), the app search, the sliders,
  # and the gateway toggle, plus the session div the client boots from.
  # Add rides the SSR gated (no app chosen at mount).
  test "GET /pricing renders the calculator's SSR inside the mount point", %{conn: conn} do
    :ok = FluxVale.Seeds.seed_pricing!()

    conn = get(conn, ~p"/pricing")
    html = html_response(conn, 200)

    assert html =~ ~s(id="calculator")
    assert html =~ "Cost calculator"
    assert html =~ ~s(id="pricing-calculator")
    assert html =~ "data-phx-session"

    # The default state is small's rungs, priced through price_allocation
    # with no service toggled on — the hero total is the calculator's own
    # copy of the numbers.
    allocation = %{cpu_cores: Decimal.new("0.5"), memory_mb: 512, storage_gb: 10}
    priced = Pricing.price_allocation(allocation)

    assert html =~ Pricing.format_monthly_rate(priced.monthly_cents)
    assert html =~ "#{Pricing.format_usd(priced.stopped_monthly_cents)}/mo while stopped"
    assert html =~ "0.5 CPU · 512 MB · 10 GB"

    # The app search field, the sliders, the gated Add button, and the
    # services form ride the SSR.
    assert html =~ ~s(id="calculator-app-filter")
    assert html =~ "Search apps"
    assert html =~ ~s(id="resource-cpu-cores")
    assert html =~ ~s(id="calculator-services-form")
    assert html =~ "Add more instances"
    # The bare attribute only: the class list carries disabled:… tokens,
    # so a loose "disabled" match would pass on an enabled button too.
    assert html =~ ~r{<button[^>]*id="calculator-add-instances"[^>]*\sdisabled(?=[\s=/>])}
  end

  # #440: the tiers left the page — the seeded slugs render nowhere, on
  # the full SSR (page chrome plus calculator). The opaque phx/CSRF
  # tokens are stripped first: random base64 could carry a slug at an
  # attribute edge by chance, which is noise, not rendered copy.
  test "GET /pricing renders no size names", %{conn: conn} do
    :ok = FluxVale.Seeds.seed_pricing!()

    html =
      conn
      |> get(~p"/pricing")
      |> html_response(200)
      |> strip_opaque_tokens()

    refute html =~ ~r/\b(micro|small|medium|standard|plus|pro)\b/i
    refute html =~ "size-chip"
  end

  # The gateway's toggle prices from the accessor — its flat rate shows
  # as a line item inside the calculator's SSR, with the Tailscale
  # explainer beside it (#469). Custom domains are not estimated at all
  # (ADR-0040 Amendment 2 made them free): no toggle, no copy, nothing.
  test "GET /pricing renders the gateway line item with no domain copy", %{conn: conn} do
    conn = get(conn, ~p"/pricing")
    html = html_response(conn, 200)

    gateway_rate = Pricing.format_usd(AccessGateway.monthly_cents())

    # The line item keeps the #206 qualifier: the add-on rate reads
    # "+rate/mo ..., billed hourly" on the SSR surface too.
    gateway_line = "+#{gateway_rate}/mo per gateway, billed hourly"

    assert html =~ "Private access gateway"
    assert html =~ gateway_line
    assert html =~ "Built on Tailscale"

    # The calculator carries no custom-domain copy anywhere — the grep
    # is the contract, not just the toggle's absence. Opaque phx/CSRF
    # tokens are stripped first (the file's own hazard note): their
    # random base64 could carry "DNS" or "domain" at an attribute edge
    # by chance and flake the refute.
    without_head = String.split(html, "<body>")
    body = strip_opaque_tokens(List.last(without_head))

    refute body =~ ~r/domain/i
    refute body =~ "topped-up"
    refute body =~ "Hostnames under"
    refute body =~ "DNS"
    refute body =~ "Free on"
  end

  test "GET /pricing states the billing model from the accessors", %{conn: conn} do
    conn = get(conn, ~p"/pricing")
    html = strip_opaque_tokens(html_response(conn, 200))

    welcome = Pricing.format_usd(Accounts.welcome_grant_cents())

    assert html =~ "You top up your wallet in USD"
    assert html =~ "Apps bill hourly against your wallet balance"
    assert html =~ "New accounts start with #{welcome} in their wallet."
    assert html =~ "There are no subscriptions"
    assert html =~ "your apps stop running and their charges stop with them"
    assert html =~ "Stopped apps keep their storage fee"
    assert html =~ "negative for 30 days deletes your data"
    assert html =~ "warnings 7 days and 1 day before deletion"

    # #472: the credits vocabulary left the surface with the rewrite.
    refute html =~ "credit"
  end

  test "meta: branded title, description, canonical", %{conn: conn} do
    html =
      conn
      |> get(~p"/pricing")
      |> html_response(200)

    assert [_match, title] = Regex.run(~r{<title[^>]*>(.*)</title>}s, html)
    assert title == "Pricing · FluxVale"

    assert html =~
             ~s(name="description" content="Prices follow the resources you choose. Estimate your monthly cost with the live calculator.")

    assert html =~ ~s(rel="canonical" href="https://fluxvale.com/pricing")
    # The pricing card (#962), the description as the alt.
    assert html =~ ~s(property="og:image" content="https://fluxvale.com/images/og/pricing.png">)
    assert html =~ ~s(property="og:image:width" content="1200">)
    assert html =~ ~s(property="og:image:height" content="630">)

    assert html =~
             ~s(property="og:image:alt" content="Prices follow the resources you choose. Estimate your monthly cost with the live calculator.">)
  end

  # #396: the links — the public chrome's nav and footer both carry the
  # Pricing link. Whitespace-tolerant matching: the nav_link slot
  # renders with newlines around the label.
  test "GET /pricing carries the Pricing nav and footer links", %{conn: conn} do
    conn = get(conn, ~p"/pricing")
    html = html_response(conn, 200)

    body =
      html
      |> String.split("<body>")
      |> List.last()

    assert length(String.split(body, ~s(href="/pricing"))) - 1 == 2
    assert body =~ ~r/href="\/pricing"[^>]*>\s*Pricing\s*<\/a>/
  end

  # The launch SEO audit lean: the Product JSON-LD carries only real
  # numbers — the ladder's floor, ceiling and class count. Parsed as
  # JSON, not substring-plausible.
  test "GET /pricing carries the Product JSON-LD with the real ladder", %{conn: conn} do
    PricingFixtures.size!(monthly_cents: 401)
    PricingFixtures.size!(monthly_cents: 177)

    html = html_response(get(conn, ~p"/pricing"), 200)

    # [^>]*, not a pinned open tag: a conditional (:if) script root
    # carries LiveView's phx-r attribute on render.
    [block] =
      Regex.run(
        ~r{<script[^>]*id="ld-json-pricing">\s*(.*?)\s*</script>}s,
        html,
        capture: :all_but_first
      )

    ld = Jason.decode!(block)

    assert ld["@context"] == "https://schema.org"
    assert ld["@type"] == "Product"
    assert ld["url"] == "https://fluxvale.com/pricing"
    assert ld["brand"] == %{"@type" => "Brand", "name" => "FluxVale"}

    # The seeded floor is 177 cents and the dearest class 401 — the
    # lowPrice and highPrice are their bare decimals, not the display
    # "$1.77", and offerCount is the two seeded classes.
    assert ld["offers"] == %{
             "@type" => "AggregateOffer",
             "lowPrice" => "1.77",
             "highPrice" => "4.01",
             "offerCount" => 2,
             "priceCurrency" => "USD"
           }
  end

  # No seeded floor, no honest price claim: the script stays off (the
  # nil branch of json_ld/0), never a guessed price.
  test "GET /pricing ships no JSON-LD on an unseeded table", %{conn: conn} do
    html = html_response(get(conn, ~p"/pricing"), 200)

    refute html =~ "ld-json-pricing"
  end

  defp strip_opaque_tokens(html) do
    # Class attributes are styling tokens, never copy (icon sizing alone
    # carries "-micro" fragments); the phx/CSRF values are random base64.
    # None of those are rendered text, and all can false-positive the
    # slug check, so only the markup's text survives them.
    without_view_tokens = Regex.replace(~r/data-phx-(session|static)="[^"]*"/, html, "")
    without_csrf = Regex.replace(~r/name="csrf-token" content="[^"]*"/, without_view_tokens, "")
    Regex.replace(~r/class="[^"]*"/, without_csrf, "")
  end
end
