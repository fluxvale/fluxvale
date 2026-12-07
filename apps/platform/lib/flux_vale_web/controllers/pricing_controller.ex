defmodule FluxValeWeb.PricingController do
  @moduledoc """
  The public pricing page (#440): the product's cost-truth surface, a
  single curve-priced calculator — resource sliders in, one total out
  (PikaPods pattern; the tiers left the page with #440's restructure).
  Anonymous-OK like the catalog (#164, ADR-00025). The interactive
  calculator renders in the page's marked section: the controller-
  embedded PricingCalculatorLive prices through price_allocation/1 and
  the service accessors directly, so no price literal ships in a
  template. The controller keeps only the SEO assigns and the welcome
  grant the billing band renders.
  """

  use FluxValeWeb, :controller

  alias FluxVale.Accounts
  alias FluxVale.Pricing
  alias FluxValeWeb.Seo

  @pricing_description "Prices follow the resources you choose. Estimate your monthly cost with the live calculator."

  # The pricing card (#962) — declared once, read by the og-images
  # contract test.
  @og_image "/images/og/pricing.png"

  @doc "The page's one-line summary — the SEO meta and /llms.txt's link line (#962)."
  @spec description() :: String.t()
  def description, do: @pricing_description

  @doc "The pricing card's path (#962)."
  @spec og_image() :: String.t()
  def og_image, do: @og_image

  def show(conn, _params) do
    conn
    |> assign(:page_title, "Pricing · FluxVale")
    |> assign(:page_description, @pricing_description)
    |> assign(:canonical_path, "/pricing")
    |> assign(:og_image_path, @og_image)
    |> assign(:welcome_grant_cents, Accounts.welcome_grant_cents())
    |> assign(:json_ld, json_ld())
    |> render(:show)
  end

  # The pricing page's Product block (the launch SEO audit lean):
  # shaped like Google's product rich result, carrying only numbers the
  # page itself shows — the compute-class floor, ceiling and class
  # count (Pricing.offer_ladder/0, the floor the same "from" price the
  # landing band and catalog cards render, compute only since #558;
  # the description points at resources, so nothing claims storage is
  # included). aggregateRating and review stay out (#1027): no
  # customer reviews exist yet, and Google's spam policies forbid the
  # business writing its own — an unmet recommendation, never a fake
  # rating. No seeded floor, no honest price claim: the assign is
  # nil and the template skips the script, never a guessed price.
  defp json_ld do
    case Pricing.offer_ladder() do
      nil ->
        nil

      %{floor_cents: floor, ceiling_cents: ceiling, class_count: count} ->
        Jason.encode!(
          %{
            "@context" => "https://schema.org",
            "@type" => "Product",
            "name" => "FluxVale managed cloud platform",
            "description" => @pricing_description,
            "image" => Seo.canonical_origin() <> Seo.default_og_image_path(),
            "url" => Seo.canonical_origin() <> "/pricing",
            "brand" => %{"@type" => "Brand", "name" => "FluxVale"},
            "offers" => %{
              "@type" => "AggregateOffer",
              "lowPrice" => usd_amount(floor),
              "highPrice" => usd_amount(ceiling),
              "offerCount" => count,
              "priceCurrency" => "USD"
            }
          },
          escape: :html_safe
        )
    end
  end

  # Schema.org wants a bare decimal ("5.00"), not the display "$5.00".
  defp usd_amount(cents), do: :erlang.float_to_binary(cents / 100, decimals: 2)
end
