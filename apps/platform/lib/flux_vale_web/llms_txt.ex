defmodule FluxValeWeb.LlmsTxt do
  @moduledoc """
  The `/llms.txt` body (#962): the site map AND the quickstart, in the
  llmstxt.org shape — an H1, a one-sentence blockquote, then sections
  of `- [Title](URL): one-line summary` links.

  Generated, never hand-maintained: the quickstart is
  `FluxValeWeb.AgentPrompt.prompt/1` verbatim — the same fixture the
  `/agent` panel and the dashboard's onboarding modal render — and
  every link comes from a loader (docs pages, published blog posts,
  the catalog read the sitemap makes, the controllers' own meta
  descriptions). The file cannot drift from the site it maps.

  One deliberate exception: the "API & automation" group curates three
  slugs by hand (cli, mcp, terraform — the pages the owner named), so
  that one list is a curation choice, not a loader fact; the choice is
  stated in the PR body.

  The catalog read is the only fallible slice: if it raises, the
  catalog section drops out and the rest of the map still renders —
  a 500 on llms.txt would hide the whole file. The failure is LOUD
  (Logger.error) even though the page stays up.
  """

  alias FluxVale.Blog
  alias FluxVale.Catalog.App
  alias FluxVale.Compare
  alias FluxVale.Docs
  alias FluxValeWeb.AgentPrompt
  alias FluxValeWeb.BlogController
  alias FluxValeWeb.CatalogController
  alias FluxValeWeb.CompareController
  alias FluxValeWeb.PolicyController
  alias FluxValeWeb.PricingController
  alias FluxValeWeb.Seo

  require Logger

  @doc "The `/llms.txt` body."
  @spec build() :: String.t()
  def build do
    origin = Seo.canonical_origin()

    sections =
      Enum.reject(
        [
          setup_section(),
          product_section(origin),
          catalog_section(origin),
          comparisons_section(origin),
          docs_section(origin),
          api_section(origin),
          policies_section(origin),
          blog_section(origin)
        ],
        &is_nil/1
      )

    Enum.join([header() | sections], "\n\n") <> "\n"
  end

  # One sentence, grounded in the landing's own hero copy — no
  # invented claims.
  defp header do
    String.trim("""
    # FluxVale

    > FluxVale deploys open-source apps as managed cloud instances, \
    for the teams that self-host and for the agents that work for them.

    Every docs page is linked below at its raw Markdown (`.md`) URL; \
    `/llms-full.txt` concatenates the whole docs corpus.
    """)
  end

  # The quickstart: the public setup prompt verbatim, so the panel,
  # the modal, and this file cannot fork.
  defp setup_section do
    "## Set up with your agent\n\n" <> AgentPrompt.prompt(AgentPrompt.public_context())
  end

  defp product_section(origin) do
    "## Product\n\n" <>
      link_line("Pricing", "#{origin}/pricing", PricingController.description())
  end

  defp catalog_section(origin) do
    apps = catalog_apps()

    if apps == [] do
      nil
    else
      index =
        link_line("Catalog", "#{origin}/catalog", CatalogController.description())

      app_lines =
        Enum.map(apps, fn app ->
          link_line(
            app.name,
            "#{origin}/catalog/#{app.slug}",
            app.tagline || CatalogController.description()
          )
        end)

      "## Catalog\n\n" <> Enum.join([index | app_lines], "\n")
    end
  end

  # The lane's index line rides the controller's own meta description
  # (#992: description/0 is the pattern every public controller
  # carries, read here), then every page at its .md URL (the docs
  # lane's rule: agents get the raw markdown). The link text is the
  # page's title, the summary its description. An empty compare tree
  # drops the section, the same shape as the docs arm.
  defp comparisons_section(origin) do
    pages = Compare.all_pages()

    if pages == [] do
      nil
    else
      lines = [
        link_line("Compare", "#{origin}/compare", CompareController.description())
        | Enum.map(pages, fn page -> compare_page_line(origin, page) end)
      ]

      "## Comparisons\n\n" <> Enum.join(lines, "\n")
    end
  end

  defp compare_page_line(origin, page) do
    link_line(page.title, "#{origin}/compare/#{page.slug}.md", page.description)
  end

  # Every page at its .md URL (DocsController serves the source there),
  # grouped by section in sidebar order. An empty docs tree drops the
  # section, the same shape as the catalog arm.
  defp docs_section(origin) do
    sections = Docs.sections_with_pages()

    if sections == [] do
      nil
    else
      joined =
        sections
        |> docs_groups(origin)
        |> Enum.join("\n\n")

      "## Docs\n\n" <> joined
    end
  end

  defp docs_groups(sections, origin) do
    Enum.map(sections, fn {section, pages} ->
      lines = Enum.map(pages, fn page -> docs_page_line(origin, page) end)
      Enum.join(["### #{section.title}" | lines], "\n")
    end)
  end

  defp docs_page_line(origin, page) do
    link_line(page.title, "#{origin}/docs/#{page.section}/#{page.slug}.md", page.description)
  end

  # The API surface is what agents come for, so the MCP / CLI /
  # Terraform pages repeat here as a curated group (they also sit in
  # their docs section above). No automation pages, no section.
  defp api_section(origin) do
    automation_pages = Docs.pages("automation")

    lines =
      automation_pages
      |> Enum.filter(&(&1.slug in ["cli", "mcp", "terraform"]))
      |> Enum.map(fn page ->
        link_line(page.title, "#{origin}/docs/automation/#{page.slug}.md", page.description)
      end)

    if lines == [] do
      nil
    else
      "## API & automation\n\n" <> Enum.join(lines, "\n")
    end
  end

  defp policies_section(origin) do
    descriptions = PolicyController.descriptions()

    lines = [
      link_line("Refund policy", "#{origin}/policies/refund", descriptions.refund),
      link_line("Terms of Service", "#{origin}/policies/terms", descriptions.terms),
      link_line(
        "Acceptable Use Policy",
        "#{origin}/policies/acceptable-use",
        descriptions.acceptable_use
      ),
      link_line("Privacy policy", "#{origin}/policies/privacy", descriptions.privacy)
    ]

    "## Policies\n\n" <> Enum.join(lines, "\n")
  end

  defp blog_section(origin) do
    post_lines =
      Enum.map(Blog.published(), fn post ->
        link_line(post.title, "#{origin}/blog/#{post.slug}", post.description)
      end)

    index = link_line("Blog", "#{origin}/blog", BlogController.description())

    "## Blog\n\n" <> Enum.join([index | post_lines], "\n")
  end

  defp link_line(title, url, summary) do
    "- [#{one_line(title)}](#{url}): #{one_line(summary)}"
  end

  # Taglines and titles are free-form content; a stray newline would
  # break the one-line `- [Title](URL): summary` shape llms.txt is.
  defp one_line(text) do
    String.replace(text, ["\r\n", "\n", "\r"], " ")
  end

  # The same public seam the sitemap reads (#164). If the catalog is
  # unreachable the read raises — rescue to an empty list so the
  # section degrades instead of 500ing the whole map away. The rescue
  # stays deliberately broad (a read failure is any failure — DB
  # outage, schema drift, a code bug all mean "no catalog data"), and
  # the failure is logged so the degraded map is never silent.
  # ExUnit cannot simulate a DB outage (DBConnection reconnects by
  # design); the controller test forces the raise by dropping the
  # table inside its sandboxed transaction.
  defp catalog_apps do
    App
    |> Ash.Query.for_read(:read, %{}, actor: nil)
    |> Ash.Query.sort(:slug)
    |> Ash.read!()
  rescue
    read_error ->
      Logger.error("llms.txt catalog read failed: " <> Exception.message(read_error))
      []
  end
end
