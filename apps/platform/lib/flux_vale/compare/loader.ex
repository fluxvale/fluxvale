defmodule FluxVale.Compare.Loader do
  @moduledoc """
  The boot-time compile for the comparison lane (ADR-0044 Am. 3) —
  the blog loader's semantics (ADR-00025 §1). Reads
  `priv/content/compare/*.md` (the synced copy of `docs/compare`),
  renders the prose once through `FluxVale.Markdown`, splits the FAQ
  section out, and publishes the page set to `:persistent_term` —
  per-request cost is a term lookup, a deploy publishes. Comparisons
  are site content, not docs corpus: they never join `/llms-full.txt`.

  Invalid content fails the load loudly (CI's `mix compare.lint`
  catches the source tree first; boot is the backstop on the priv
  copy). Dev hot reload rides `reload_if_changed!/0` —
  `FluxVale.Compare.maybe_hot_reload/0` gates it.
  """

  alias FluxVale.Compare.Lint
  alias FluxVale.Compare.Page
  alias FluxVale.Docs.Faq
  alias FluxVale.Markdown

  @pages_key {__MODULE__, :pages}
  @stamp_key {__MODULE__, :stamp}

  @doc """
  Lints and compiles a content directory and publishes it to
  persistent_term. Raises `ArgumentError` on lint failure — a bad
  page stops the boot, never serves half-parsed. A missing content
  root also raises (ADR-0044 §2 made the tree sync-generated: a
  silent empty boot would serve a content-less /compare with no
  trace).
  """
  @spec load!(Path.t() | nil) :: :ok
  def load!(dir \\ nil) do
    dir = dir || default_dir()

    ensure_content_root!(dir)

    case Lint.check(dir) do
      :ok ->
        :ok

      {:error, errors} ->
        raise ArgumentError, "compare content failed lint:\n" <> Enum.join(errors, "\n")
    end

    # The stamp is read BEFORE compiling: an edit landing between the
    # two would otherwise publish new files under the old stamp, and
    # the next reload would skip them (a dev-only window, closed
    # anyway).
    stamp = stamp(dir)
    pages = compile(dir)

    :persistent_term.put(@pages_key, pages)
    :persistent_term.put(@stamp_key, stamp)
    :ok
  end

  @doc "The published page set (slug order) — the zero-cost read."
  @spec loaded() :: [Page.t()]
  def loaded, do: :persistent_term.get(@pages_key, [])

  @doc """
  Dev hot reload: stat-stamps a content directory and recompiles only
  when something changed (edit, add, remove). Raises through `load!/1`
  when the new content is invalid.
  """
  @spec reload_if_changed!(Path.t() | nil) :: :ok
  def reload_if_changed!(dir \\ nil) do
    dir = dir || default_dir()
    current = :persistent_term.get(@stamp_key, nil)

    if stamp(dir) != current do
      load!(dir)
    else
      :ok
    end
  end

  @doc "The content dir this release carries (ADR-0044 Am. 3's synced path)."
  @spec default_dir() :: Path.t()
  def default_dir, do: Application.app_dir(:flux_vale, "priv/content/compare")

  defp compile(dir) do
    dir
    |> Lint.file_paths()
    |> Enum.map(&build_page/1)
  end

  # The sync made the tree build-generated (ADR-0044 §2) — a missing
  # root is "the sync never ran", which must stop the boot loudly
  # instead of serving a content-less surface (the sync script's own
  # stance, mirrored at the loader backstop).
  defp ensure_content_root!(dir) do
    unless File.dir?(dir) do
      raise ArgumentError,
            "compare content directory missing: #{dir} (run mix content.sync — ADR-0044 §2)"
    end
  end

  defp build_page(path) do
    {:ok, attrs, body} = Lint.parse(path)
    {prose, faq_markdown} = Lint.faq_split(body)

    %Page{
      title: attrs["title"],
      description: attrs["description"],
      slug: attrs["slug"],
      left_name: attrs["pair"]["left"]["name"],
      left_url: attrs["pair"]["left"]["url"],
      right_name: attrs["pair"]["right"]["name"],
      right_url: attrs["pair"]["right"]["url"],
      verified: verified_date(attrs["verified"]),
      sources: attrs["sources"],
      feature_table: attrs["feature_table"]["groups"],
      further_reading: attrs["further_reading"],
      body_html: Markdown.render(prose),
      faq: faq_items(faq_markdown),
      source_path: path
    }
  end

  # load!/1 linted this tree first, so the FAQ slice parses clean and
  # the date parses — the bang calls cannot miss here.
  defp faq_items(faq_markdown) do
    {:ok, items} = Faq.parse(faq_markdown)

    Enum.map(items, fn %{question: question, answer_markdown: answer_markdown} ->
      %{
        question: question,
        answer_html: Markdown.render(answer_markdown),
        answer_text: Faq.answer_text(answer_markdown)
      }
    end)
  end

  # yaml_elixir hands dates over as ISO strings (probed — quoted or
  # not), and the lint already guaranteed parseability by the time the
  # loader runs.
  defp verified_date(iso_date) do
    {:ok, date} = Date.from_iso8601(iso_date)
    date
  end

  # The reload stamp: per file, name + size + mtime + a content
  # digest. File.stat reports no subsecond precision, so a same-second
  # edit that preserves the byte count would read as unchanged without
  # the digest. It is change detection, not a security hash.
  defp stamp(dir) do
    for path <- Lint.file_paths(dir) do
      stat = File.stat!(path)
      contents = File.read!(path)
      {Path.basename(path), stat.size, stat.mtime, :crypto.hash(:sha256, contents)}
    end
  end
end
