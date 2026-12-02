defmodule FluxValeWeb.LlmsFullTxt do
  @moduledoc """
  The `/llms-full.txt` body (#962): the complete docs corpus as one
  markdown document — every section in order, every page in order, one
  `---` between pages. For agents with large context windows;
  `/llms.txt` is the shorter site map and the agent quickstart (the
  setup prompt lives there, not here).

  Budget note: keep the corpus under roughly 100k–150k tokens. Today's
  13 pages sit far under it. When growth crosses the line, curation
  (core concepts, authentication, endpoints, SDKs — not every
  changelog) becomes a deliberate content decision; this module
  generates everything the loaders have until then — no curation code.

  Pages render through `FluxVale.Docs.markdown/1` — the same shaper
  the `/docs/:section/:slug.md` route serves, so the two surfaces
  cannot drift: frontmatter stripped, `# {title}` plus the description
  line prepended when the body has no H1.
  """

  alias FluxVale.Docs

  @doc "The `/llms-full.txt` body."
  @spec build() :: String.t()
  def build do
    pages = Enum.map(Docs.all_pages(), &Docs.markdown/1)

    header = """
    # FluxVale — the complete docs corpus

    The full text of every docs page, in section order then page order, \
    one `---` between pages. `/llms.txt` is the site map and the agent \
    quickstart.
    """

    # The `---` is strictly a BETWEEN-PAGES separator; the header just
    # ends with a blank line.
    String.trim(header) <> "\n\n" <> Enum.join(pages, "\n\n---\n\n") <> "\n"
  end
end
