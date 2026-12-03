defmodule FluxValeWeb.PolicyController do
  @moduledoc """
  Customer-facing policy pages (#140): the refund policy publishes at
  `/policies/refund`, linked from the top-up flow before payment. Public
  and anonymous-OK like the catalog (#164) — a policy the buyer can't
  read before paying isn't a policy. The Terms of Service and the
  Acceptable Use Policy (#365) publish beside it, as does the privacy
  policy (fv332 D5, Nov 2026 — Google's sign-in branding asks for it,
  and it should exist on its own merits).
  """

  use FluxValeWeb, :controller

  @refund_description "FluxVale wallet balance is non-refundable and never expires"
  @terms_description "The agreement between you and FluxVale"
  @acceptable_use_description "What you may and may not run on FluxVale"
  @privacy_description "What FluxVale collects, what it never collects, and how your data is handled"

  # The four policy cards (#962) — declared once, read by the og-images
  # contract test.
  @og_images %{
    refund: "/images/og/policy-refund.png",
    terms: "/images/og/policy-terms.png",
    acceptable_use: "/images/og/policy-acceptable-use.png",
    privacy: "/images/og/policy-privacy.png"
  }

  @doc "The four policy pages' one-line summaries — the SEO meta and /llms.txt's link lines (#962)."
  @spec descriptions() :: %{
          refund: String.t(),
          terms: String.t(),
          acceptable_use: String.t(),
          privacy: String.t()
        }
  def descriptions do
    %{
      refund: @refund_description,
      terms: @terms_description,
      acceptable_use: @acceptable_use_description,
      privacy: @privacy_description
    }
  end

  @doc "The four policy cards' paths, keyed like descriptions/0 (#962)."
  @spec og_images() :: %{
          refund: String.t(),
          terms: String.t(),
          acceptable_use: String.t(),
          privacy: String.t()
        }
  def og_images, do: @og_images

  def refund(conn, _params) do
    conn
    |> assign(:page_title, "Refund policy · FluxVale")
    |> assign(:page_description, @refund_description)
    |> assign(:canonical_path, "/policies/refund")
    |> assign(:og_image_path, @og_images.refund)
    |> render(:refund)
  end

  def terms(conn, _params) do
    conn
    |> assign(:page_title, "Terms of Service · FluxVale")
    |> assign(:page_description, @terms_description)
    |> assign(:canonical_path, "/policies/terms")
    |> assign(:og_image_path, @og_images.terms)
    |> render(:terms)
  end

  def acceptable_use(conn, _params) do
    conn
    |> assign(:page_title, "Acceptable Use Policy · FluxVale")
    |> assign(:page_description, @acceptable_use_description)
    |> assign(:canonical_path, "/policies/acceptable-use")
    |> assign(:og_image_path, @og_images.acceptable_use)
    |> render(:acceptable_use)
  end

  def privacy(conn, _params) do
    conn
    |> assign(:page_title, "Privacy policy · FluxVale")
    |> assign(:page_description, @privacy_description)
    |> assign(:canonical_path, "/policies/privacy")
    |> assign(:og_image_path, @og_images.privacy)
    |> render(:privacy)
  end
end
