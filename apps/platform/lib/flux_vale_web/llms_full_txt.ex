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

  Pages whose body already opens with an H1 stand as-is; pages whose
  title lives only in the frontmatter (all of today's) get `# {title}`
  plus the description line prepended, so the corpus reads the way the
  rendered pages do.
  """

  alias FluxVale.Docs
  alias FluxVale.Markdown

  @doc "The `/llms-full.txt` body."
  @spec build() :: String.t()
  def build do
    pages = Enum.map(Docs.all_pages(), &page_markdown/1)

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

  defp page_markdown(page) do
    # The source passed lint and parse at load — it cannot fail here.
    {:ok, _frontmatter, raw_body} = Markdown.parse(page.source)
    body = String.trim(raw_body)

    first_line =
      body
      |> String.split("\n", parts: 2)
      |> hd()

    if String.starts_with?(first_line, "# ") do
      body
    else
      "# #{page.title}\n\n#{page.description}\n\n#{body}"
    end
  end
end
