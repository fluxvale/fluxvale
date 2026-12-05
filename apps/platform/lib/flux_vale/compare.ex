defmodule FluxVale.Compare do
  @moduledoc """
  The comparison pages' seam (ADR-0044 Am. 3): boot-compiled markdown
  pages under `/compare` — the blog and docs shape (boot-compiled,
  persistent_term reads, zero client JS). Slice 2's web layer reads
  this module, never the Loader/Lint internals. Comparisons are site
  content, not docs corpus — they never join `/llms-full.txt`.
  """

  alias FluxVale.Compare.Loader
  alias FluxVale.Compare.Page
  alias FluxVale.Markdown

  @doc "Every loaded comparison page, slug order."
  @spec all_pages() :: [Page.t()]
  def all_pages, do: Loader.loaded()

  @doc "One page by slug; `nil` when absent."
  @spec get(String.t()) :: Page.t() | nil
  def get(slug), do: Enum.find(all_pages(), &(&1.slug == slug))

  @doc """
  Dev-only hot reload (`compare_hot_reload: true` in dev.exs): the
  docs seam's semantics verbatim for the compare tree — stat-check
  the content dir and recompile when it changed, so editing a page
  locally needs no restart. The flag is unset in test/prod — a no-op
  there.
  """
  @spec maybe_hot_reload() :: :ok
  def maybe_hot_reload do
    if Application.get_env(:flux_vale, :compare_hot_reload, false) do
      Loader.reload_if_changed!()
    else
      :ok
    end
  end

  @doc """
  One page's markdown as served at `/compare/<slug>.md` — the whole
  page as agents read it (Umami's own `.md` shape): the `#` title,
  the `> ` description blockquote, the verified line, the sources, the
  feature table as real markdown tables (`###` group heading per
  group, the `Feature | FluxVale | <competitor>` header, `Yes`/`No`
  for the boolean cells), then the body verbatim — FAQ section
  included, the way the HTML page renders it end to end.

  The single shaper for the `.md` route; llms.txt links the page
  there, so the raw markdown cannot drift from what the page renders.
  """
  @spec markdown(Page.t()) :: String.t()
  def markdown(%Page{} = page) do
    # The source passed lint and parse at load — the body cannot fail
    # to parse here.
    {:ok, _attrs, body} = Markdown.parse_file(page.source_path)

    header = [
      "# #{page.title}\n\n",
      "> #{page.description}\n\n",
      "Feature table last verified: #{verified_month(page)}\n\n",
      sources_markdown(page),
      "\n",
      tables_markdown(page)
    ]

    IO.iodata_to_binary([header, String.trim_trailing(body), "\n"])
  end

  @doc """
  The page's `verified` date as "Month YYYY" ("December 2026") — the
  one formatter for the verified line: the templates' visible line and
  the markdown shaper's cannot drift.
  """
  @spec verified_month(Page.t()) :: String.t()
  def verified_month(%Page{verified: date}), do: Calendar.strftime(date, "%B %Y")

  # The sources as a `- label: url` list, one per line, then a blank
  # line before the tables.
  defp sources_markdown(%Page{sources: sources}) do
    lines =
      Enum.map(sources, fn source ->
        "- #{source["label"]}: #{source["url"]}\n"
      end)

    [lines, "\n"]
  end

  # One `###` group heading + a real markdown table per group — the
  # frontmatter data rendered back to the markdown the HTML page
  # renders visually. Cell mapping: `true` is "Yes", `false` is "No",
  # a string rides verbatim except the pipe escape below (the lint
  # caps it at 60 characters). The right column key is the slug (the
  # lint pins slug = pair.right slugified and the path-safe format, so
  # the row keys, the slug and the header cannot disagree).
  defp tables_markdown(%Page{} = page) do
    Enum.map_intersperse(page.feature_table, "\n", fn group ->
      rows =
        Enum.map(group["rows"], fn row ->
          feature = md_cell(row["feature"])

          "| #{feature} | #{cell(row["fluxvale"])} | #{cell(row[page.slug])} |\n"
        end)

      [
        "### #{group["name"]}\n\n",
        "| Feature | FluxVale | #{page.right_name} |\n",
        "| --- | --- | --- |\n",
        rows,
        "\n"
      ]
    end)
  end

  defp cell(true), do: "Yes"
  defp cell(false), do: "No"
  defp cell(value) when is_binary(value), do: md_cell(value)

  # A literal pipe would split the markdown table cell into columns:
  # the GFM escape keeps the author's text one column, so a cell like
  # "EU | US" renders as written and the row stays three wide.
  defp md_cell(value), do: String.replace(value, "|", "\\|")
end
