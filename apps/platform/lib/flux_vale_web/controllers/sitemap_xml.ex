defmodule FluxValeWeb.SitemapXML do
  @moduledoc """
  `/sitemap.xml` document builder (#164, ADR-00025 §3+4; blog posts
  joined with the blog lane, the roadmap with the content lane #980).

  Deliberately NOT a `.heex` template: LiveView's `root_tag_attribute`
  (`phx-r`, config.exs — diff-tracking aid for HTML templates) injects a
  **valueless** attribute into the compiled template's root tag, and XML
  requires every attribute to carry a value — a HEEx sitemap ships
  `<urlset phx-r …>` and stops being well-formed. Plain XML building keeps
  the sitemap parser-clean.

  All URLs are the canonical prod origin always (staging serves prod URLs
  by design, ADR-00025). Drafts never appear — the sitemap mirrors
  exactly what the prod blog index and feed advertise. The roadmap
  (#980) joins the static slice with a lastmod: the content file's
  `last_updated` frontmatter, the date an edit declares. The board's
  URLs left with the board (#980: retired, redirects answer the
  addresses).

  The public docs ride bare locs (#962): ADR-0044 deferred docs URLs
  here because evergreen pages have no honest `lastmod` — the launch
  SEO pass called the deferral in, and the static slice's bare-loc
  shape settles the semantics. The slice covers the docs index,
  /docs/agents (a literal route, not a section), one URL per section,
  and one URL per page.
  """

  alias FluxVale.Blog.Post
  alias FluxVale.Docs.Page
  alias FluxValeWeb.Seo
  alias FluxValeWeb.XML

  @urlset_xmlns "http://www.sitemaps.org/schemas/sitemap/0.9"

  @doc """
  Builds the urlset for `home + /catalog + /compare + /pricing +
  /blog + published policy pages + one URL per app (lastmod = the
  app's updated_at date) + one URL per published blog post (lastmod =
  the post's date)`. /roadmap rides the static slice with its own
  lastmod (#980: the content file's `last_updated` frontmatter). The
  docs tree rides bare locs (#962): the index, /docs/agents, one URL
  per section, one per page — no lastmod, per ADR-0044's follow-up.
  The comparison pages (#992) ride one URL per page with `<lastmod>` =
  the page's `verified` date — an honest lastmod, the roadmap's
  precedent: the date the tables were last re-checked.
  """
  @spec build(
          [struct()],
          [Post.t()],
          [{FluxVale.Docs.Sections.section(), [Page.t()]}],
          Date.t(),
          [FluxVale.Compare.Page.t()]
        ) ::
          iodata()
  def build(apps, posts, docs_sections, roadmap_lastmod, compare_pages) do
    # ADR-00025 §3's static slice: the landing, the catalog index, the
    # comparison index (#992), the pricing page (#396), the blog index,
    # and the published policy pages (#140) — canonical public URLs
    # without a lastmod (nothing timestamped to show).
    static_urls = [
      Seo.canonical_origin() <> "/",
      Seo.canonical_origin() <> "/catalog",
      Seo.canonical_origin() <> "/compare",
      Seo.canonical_origin() <> "/pricing",
      Seo.canonical_origin() <> "/blog",
      Seo.canonical_origin() <> "/policies/refund",
      Seo.canonical_origin() <> "/policies/terms",
      Seo.canonical_origin() <> "/policies/acceptable-use",
      # fv332 D5 added privacy after this slice shipped — the SEO lean
      # closes the omission (a published policy like its siblings).
      Seo.canonical_origin() <> "/policies/privacy"
    ]

    [
      ~s(<?xml version="1.0" encoding="UTF-8"?>),
      ~s(<urlset xmlns="#{@urlset_xmlns}">),
      for loc <- static_urls do
        ["<url><loc>", XML.escape(loc), "</loc></url>"]
      end,
      roadmap_url(roadmap_lastmod),
      docs_urls(docs_sections),
      compare_urls(compare_pages),
      for app <- apps do
        [
          "<url><loc>",
          XML.escape(Seo.canonical_origin() <> "/catalog/#{app.slug}"),
          "</loc><lastmod>",
          lastmod(app),
          "</lastmod></url>"
        ]
      end,
      for post <- posts do
        [
          "<url><loc>",
          XML.escape(Seo.canonical_origin() <> "/blog/#{post.slug}"),
          "</loc><lastmod>",
          Date.to_iso8601(post.date),
          "</lastmod></url>"
        ]
      end,
      "</urlset>"
    ]
  end

  defp lastmod(struct) do
    date(struct.updated_at)
  end

  # #962 — ADR-0044's deferred follow-up, called in by the launch SEO
  # pass: the docs tree joins — the index, /docs/agents (a literal
  # route beside the section param, because "agents" is a page, not a
  # section), one URL per section, one per page. Evergreen pages have
  # no honest lastmod (ADR-0044's deferral), so the static slice's
  # bare-loc shape settles it: no lastmod on any docs URL.
  defp docs_urls(docs_sections) do
    paths =
      ["/docs", "/docs/agents"] ++
        Enum.flat_map(docs_sections, &section_paths/1)

    for path <- paths do
      ["<url><loc>", XML.escape(Seo.canonical_origin() <> path), "</loc></url>"]
    end
  end

  # #992: one URL per comparison page, `<lastmod>` = the page's
  # `verified` date — the content date an edit declares, the roadmap's
  # honest-lastmod precedent (the loader validated the date at boot,
  # so the sitemap cannot ship a non-date here).
  defp compare_urls(compare_pages) do
    for page <- compare_pages do
      [
        "<url><loc>",
        XML.escape(Seo.canonical_origin() <> "/compare/#{page.slug}"),
        "</loc><lastmod>",
        Date.to_iso8601(page.verified),
        "</lastmod></url>"
      ]
    end
  end

  # The section page first, then its pages — sidebar order preserved.
  defp section_paths({section, pages}) do
    ["/docs/#{section.key}" | Enum.map(pages, &"/docs/#{section.key}/#{&1.slug}")]
  end

  # #980: the roadmap row — a static URL WITH a lastmod, the content
  # file's `last_updated` frontmatter (the date an edit declares). The
  # loader validates it at boot, so the sitemap cannot ship a
  # non-date here.
  defp roadmap_url(lastmod_date) do
    loc = Seo.canonical_origin() <> "/roadmap"

    [
      "<url><loc>",
      XML.escape(loc),
      "</loc><lastmod>",
      Date.to_iso8601(lastmod_date),
      "</lastmod></url>"
    ]
  end

  defp date(datetime) do
    datetime
    |> DateTime.to_date()
    |> Date.to_iso8601()
  end
end
