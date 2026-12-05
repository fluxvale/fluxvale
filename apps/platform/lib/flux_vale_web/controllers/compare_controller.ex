defmodule FluxValeWeb.CompareController do
  @moduledoc """
  The public comparison pages (#992, ADR-0044 Am. 3): `/compare` and
  `/compare/:slug` — plain controller+HEEx like the blog and docs
  (ADR-00025 §1), so crawlers get the full document with zero JS.
  Pages come boot-compiled from `FluxVale.Compare` (persistent_term
  reads). Unknown slugs are real 404s (the catalog's rule: the URL may
  be publicly linked, a redirect would lie to crawlers). Pages also
  serve their markdown at `/compare/<slug>.md` — the whole page as
  markdown (`Compare.markdown/1`); llms.txt links every page there,
  and the suffix rides the same `:slug` param — no extra route.

  The head carries the family OG card (`og_image/0`, the og-images
  contract test reads it), the page title verbatim (the lane's amended
  title rule: the frontmatter title is complete as authored, no
  suffix), and the markdown alternate link. The FAQPage and
  BreadcrumbList JSON-LD are built here from the exact items the
  template renders, so markup and visible content cannot drift.
  """

  use FluxValeWeb, :controller

  alias FluxVale.Compare
  alias FluxVale.Compare.Page
  alias FluxValeWeb.Seo

  @compare_description "How FluxVale compares with other managed open-source app hosts, feature by feature, every page verified against their own pages."

  # The family card (#992) — declared once, read by the og-images
  # contract test. Every comparison page shares it.
  @og_image "/images/og/comparisons.png"

  # The H1's thesis (the Umami shape: the pair rides the eyebrow, the
  # H1 states the category). Lane-level, not per-page: the content
  # grammar carries no thesis field (the lint rejects unknown
  # frontmatter), and the model sentence in the plan delta is exactly
  # this shared-category sentence.

  @doc "The index page's one-line summary — the SEO meta (and the OG card's copy)."
  @spec description() :: String.t()
  def description, do: @compare_description

  @doc "The family card's path, shared by the index and every page (#992)."
  @spec og_image() :: String.t()
  def og_image, do: @og_image

  def index(conn, _params) do
    Compare.maybe_hot_reload()

    conn
    |> assign(:page_title, "How FluxVale compares · FluxVale")
    |> assign(:page_description, @compare_description)
    |> assign(:canonical_path, "/compare")
    |> assign(:og_image_path, @og_image)
    |> assign(:pages, Compare.all_pages())
    |> render(:index)
  end

  def show(conn, %{"slug" => slug}) do
    Compare.maybe_hot_reload()

    # llms.txt links every page at its .md URL; the suffix rides the
    # same :slug param (no extra route) — serve the page-shaped
    # markdown (Compare.markdown/1). Unknown slugs 404 exactly like
    # the HTML arm.
    markdown? = String.ends_with?(slug, ".md")
    bare_slug = String.replace_suffix(slug, ".md", "")

    case Compare.get(bare_slug) do
      nil ->
        raise Phoenix.Router.NoRouteError, conn: conn, router: FluxValeWeb.Router

      %Page{} = page ->
        if markdown? do
          conn
          |> put_resp_content_type("text/markdown")
          |> send_resp(200, Compare.markdown(page))
        else
          conn
          # The lane's amended title rule: the frontmatter title is
          # complete as authored — no site suffix appended.
          |> assign(:page_title, page.title)
          |> assign(:page_description, page.description)
          |> assign(:canonical_path, "/compare/#{page.slug}")
          |> assign(:og_image_path, @og_image)
          |> assign(:markdown_alternate_path, "/compare/#{page.slug}.md")
          |> assign(:faq_json_ld, faq_json_ld(page))
          |> assign(:breadcrumb_json_ld, breadcrumb_json_ld(page))
          |> assign(:page, page)
          |> assign(:pages, Compare.all_pages())
          |> assign(:thesis, thesis())
          |> render(:show)
        end
    end
  end

  # The FAQPage payload: built from the exact items the FAQ section
  # renders (the page struct's faq list), so the markup and the
  # visible questions cannot drift. Answer text is plain
  # (answer_text/1), the docs FAQ block's pattern. Jason's :html_safe
  # mode, so raw/1 cannot break out of the script block.
  defp faq_json_ld(%Page{faq: items}) do
    questions =
      Enum.map(items, fn item ->
        %{
          "@type" => "Question",
          "name" => item.question,
          "acceptedAnswer" => %{"@type" => "Answer", "text" => item.answer_text}
        }
      end)

    Jason.encode!(
      %{
        "@context" => "https://schema.org",
        "@type" => "FAQPage",
        "mainEntity" => questions
      },
      escape: :html_safe
    )
  end

  # The BreadcrumbList — Home > Comparisons > the pair, mirroring the
  # visible crumb the template renders above the hero (the grounding
  # convention: structured data mirrors what the page renders). The
  # pair label is the same text the crumb shows; URLs are absolute
  # canonical, the last item the page itself.
  defp breadcrumb_json_ld(%Page{} = page) do
    origin = Seo.canonical_origin()
    pair = pair_label(page)

    list_items =
      [
        {"Home", "/"},
        {"Comparisons", "/compare"},
        {pair, "/compare/#{page.slug}"}
      ]
      |> Enum.with_index(1)
      |> Enum.map(fn {{name, path}, position} ->
        %{
          "@type" => "ListItem",
          "position" => position,
          "name" => name,
          "item" => origin <> path
        }
      end)

    Jason.encode!(
      %{
        "@context" => "https://schema.org",
        "@type" => "BreadcrumbList",
        "itemListElement" => list_items
      },
      escape: :html_safe
    )
  end

  # The crumb's pair label — the same string grounds the breadcrumb
  # (one composition, template and JSON-LD read the same seam).
  def pair_label(%Page{} = page) do
    gettext("%{left} vs %{right}", left: page.left_name, right: page.right_name)
  end

  @doc "The hero's thesis line — the H1, one lane-level sentence."
  @spec thesis() :: String.t()
  def thesis, do: gettext("Managed hosting for open-source apps, compared")
end
