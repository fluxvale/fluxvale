defmodule FluxValeWeb.DocsController do
  @moduledoc """
  The public docs' SSR surface (ADR-0044 §5): `/docs`,
  `/docs/:section`, `/docs/:section/:slug` — plain controller+HEEx
  like the blog (ADR-00025 §1), so crawlers get the full document with
  zero JS. Pages come boot-compiled from `FluxVale.Docs`
  (persistent_term reads); the sectioned sidebar rides the section
  and page templates as plain HTML. Unknown sections and slugs are
  real 404s — and a section with no pages is "not here", so a future
  section ships with its first page, never as an empty shell. Pages
  also serve their markdown at `/docs/:section/:slug.md` (#962) —
  page-shaped raw markdown, frontmatter stripped (`Docs.markdown/1`,
  the same shaper /llms-full.txt uses); llms.txt links every page
  there, and the suffix rides the same `:slug` param — no extra route.
  """

  use FluxValeWeb, :controller

  alias FluxVale.Docs
  alias FluxVale.Docs.Page
  alias FluxVale.Docs.Sections
  alias FluxValeWeb.Seo

  @docs_description "Guides and answers for running your apps on FluxVale"

  # The docs index card (#962) — declared once, read by the og-images
  # contract test. Sections carry theirs in `Sections`, and a page
  # shares its section's card.
  @og_image "/images/og/docs.png"

  @doc "The docs index card's path (#962)."
  @spec og_image() :: String.t()
  def og_image, do: @og_image

  def index(conn, _params) do
    Docs.maybe_hot_reload()

    conn
    |> assign(:page_title, "Docs · FluxVale")
    |> assign(:page_description, @docs_description)
    |> assign(:canonical_path, "/docs")
    |> assign(:og_image_path, @og_image)
    |> assign(:sections, Docs.sections_with_pages())
    |> assign(:breadcrumb_json_ld, breadcrumb_json_ld([{"Home", "/"}, {"Docs", "/docs"}]))
    |> render(:index)
  end

  def section(conn, %{"section" => key}) do
    Docs.maybe_hot_reload()

    sections = Docs.sections_with_pages()

    case Enum.find(sections, fn {section, _pages} -> section.key == key end) do
      nil ->
        raise Phoenix.Router.NoRouteError, conn: conn, router: FluxValeWeb.Router

      {section, pages} ->
        conn
        |> assign(:page_title, "#{section.title} · FluxVale Docs")
        |> assign(:page_description, section.description)
        |> assign(:canonical_path, "/docs/#{section.key}")
        |> assign(:og_image_path, section.og_image)
        |> assign(:sections, sections)
        |> assign(:section, section)
        |> assign(:pages, pages)
        |> assign(
          :breadcrumb_json_ld,
          breadcrumb_json_ld([
            {"Home", "/"},
            {"Docs", "/docs"},
            {section.title, "/docs/#{section.key}"}
          ])
        )
        |> render(:section)
    end
  end

  def show(conn, %{"section" => key, "slug" => slug}) do
    Docs.maybe_hot_reload()

    # llms.txt links every page at its .md URL (#962); the suffix rides
    # the same :slug param (no extra route) — serve the page-shaped
    # markdown: frontmatter stripped, title + description on top, the
    # same shaper /llms-full.txt uses (Docs.markdown/1). Unknown slugs
    # 404 exactly like the HTML arm.
    markdown? = String.ends_with?(slug, ".md")

    case Docs.get(key, String.replace_suffix(slug, ".md", "")) do
      nil ->
        raise Phoenix.Router.NoRouteError, conn: conn, router: FluxValeWeb.Router

      %Page{} = page ->
        if markdown? do
          conn
          |> put_resp_content_type("text/markdown")
          |> send_resp(200, Docs.markdown(page))
        else
          section = Sections.get(page.section)

          conn
          |> assign(:page_title, "#{page.title} · FluxVale Docs")
          |> assign(:page_description, page.description)
          |> assign(:canonical_path, "/docs/#{page.section}/#{page.slug}")
          # The page shares its section's card (#962).
          |> assign(:og_image_path, section.og_image)
          |> assign(:sections, Docs.sections_with_pages())
          |> assign(:section, section)
          |> assign(:page, page)
          |> maybe_assign_faq_json_ld(page)
          |> assign(
            :breadcrumb_json_ld,
            breadcrumb_json_ld([
              {"Home", "/"},
              {"Docs", "/docs"},
              {section.title, "/docs/#{section.key}"},
              {page.title, "/docs/#{page.section}/#{page.slug}"}
            ])
          )
          |> render(:show)
        end
    end
  end

  # #962: the docs FAQPage — present only when the page grounds it,
  # built in the controller from the exact compiled items the page
  # renders, the catalog's FAQ block pattern. The answer text is plain
  # (Faq.answer_text/1) like the catalog's items, and the encoding is
  # Jason's :html_safe mode, so raw/1 cannot break out of the script
  # block.
  defp maybe_assign_faq_json_ld(conn, %Page{faq: []}), do: conn

  defp maybe_assign_faq_json_ld(conn, %Page{faq: items}) do
    questions =
      Enum.map(items, fn item ->
        %{
          "@type" => "Question",
          "name" => item.question,
          "acceptedAnswer" => %{"@type" => "Answer", "text" => item.answer_text}
        }
      end)

    faq_json_ld =
      Jason.encode!(
        %{
          "@context" => "https://schema.org",
          "@type" => "FAQPage",
          "mainEntity" => questions
        },
        escape: :html_safe
      )

    assign(conn, :faq_json_ld, faq_json_ld)
  end

  # #962: the docs' BreadcrumbList — Home > Docs, then the section and
  # the page where present, mirroring the visible docs-crumb (the
  # grounding convention: structured data mirrors what the page
  # renders). Names and paths arrive as {name, path} tuples; URLs are
  # absolute canonical, the last item the page itself.
  defp breadcrumb_json_ld(items) do
    origin = Seo.canonical_origin()

    list_items =
      items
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
end
