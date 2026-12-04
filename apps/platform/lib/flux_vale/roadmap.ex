defmodule FluxVale.Roadmap do
  @moduledoc """
  The hand-written roadmap page's loader (#980, ADR-00055): one
  markdown file, boot-compiled and published to `:persistent_term` —
  the content lanes' semantics (ADR-00025 §1, ADR-0044 §3) for one
  page. Per-request cost is a term lookup, a deploy publishes (the
  synced priv copy rides the release).

  The repo-root `docs/roadmap.md` is the one source of truth;
  `priv/content/roadmap.md` is generated output (the
  scripts/sync-content.sh channel, ADR-0044 §2). Invalid content fails
  the load loudly — a missing or malformed file stops the boot instead
  of serving a content-less page (the blog loader's stance). Dev hot
  reload rides `reload_if_changed!/0` — `maybe_hot_reload/0` gates it.
  """

  alias FluxVale.Markdown

  @page_key {__MODULE__, :page}
  @stamp_key {__MODULE__, :stamp}

  @typedoc "The published page — the one file's compiled shape."
  @type page :: %{
          title: String.t(),
          description: String.t(),
          last_updated: Date.t(),
          body_html: String.t()
        }

  @doc """
  Compiles the roadmap file and publishes it to persistent_term.
  Raises `ArgumentError` when the file is missing, the frontmatter
  block is malformed, `title` or `description` are missing or not
  strings, or `last_updated` is not an ISO 8601 date — a bad file
  stops the boot, never serves half-parsed.
  """
  @spec load!(Path.t() | nil) :: :ok
  def load!(path \\ nil) do
    path = path || default_path()

    unless File.regular?(path) do
      raise ArgumentError,
            "roadmap content missing: #{path} (run mix content.sync — ADR-0044 §2)"
    end

    # Captured BEFORE the parse: a dev edit landing between parse and
    # stamp would otherwise publish the old page under the new file's
    # stamp, and reload_if_changed!/1 would then see no change.
    stamp = stamp(path)

    case Markdown.parse_file(path) do
      {:ok, attrs, body} ->
        :persistent_term.put(@page_key, compile(path, attrs, body))
        :persistent_term.put(@stamp_key, stamp)
        :ok

      {:error, reason} ->
        raise ArgumentError, "roadmap content invalid (#{path}): #{reason}"
    end
  end

  @doc "The published page — the zero-cost read."
  @spec loaded() :: page()
  def loaded, do: :persistent_term.get(@page_key)

  @doc "The frontmatter date — the sitemap's /roadmap lastmod."
  @spec last_updated() :: Date.t()
  def last_updated, do: loaded().last_updated

  @doc """
  Dev hot reload: stat-stamps the file and recompiles only when it
  changed (an edit). Raises through `load!/1` when the new content is
  invalid.
  """
  @spec reload_if_changed!(Path.t() | nil) :: :ok
  def reload_if_changed!(path \\ nil) do
    path = path || default_path()
    current = :persistent_term.get(@stamp_key, nil)

    if stamp(path) != current do
      load!(path)
    else
      :ok
    end
  end

  @doc """
  Dev-only hot reload (`roadmap_hot_reload: true` in dev.exs): the
  blog and docs seams' semantics verbatim — stat-check the file and
  recompile when it changed, so editing the page locally needs no
  restart. The flag is unset in test/prod — a no-op there.
  """
  @spec maybe_hot_reload() :: :ok
  def maybe_hot_reload do
    if Application.get_env(:flux_vale, :roadmap_hot_reload, false) do
      reload_if_changed!()
    else
      :ok
    end
  end

  @doc "The content file this release carries (the synced priv copy, ADR-0044 §2)."
  @spec default_path() :: Path.t()
  def default_path, do: Application.app_dir(:flux_vale, "priv/content/roadmap.md")

  # The reload stamp: size + mtime — any edit changes the pair, and
  # identical files are identical terms (the blog loader's stamp, one
  # file).
  defp stamp(path) do
    stat = File.stat!(path)
    {stat.size, stat.mtime}
  end

  defp compile(path, attrs, body) do
    %{
      title: fetch_string!(attrs, "title", path),
      description: fetch_string!(attrs, "description", path),
      last_updated: fetch_date!(attrs, "last_updated", path),
      body_html: Markdown.render(body)
    }
  end

  defp fetch_string!(attrs, key, path) do
    case Map.fetch(attrs, key) do
      {:ok, value} when is_binary(value) ->
        value

      {:ok, other} ->
        raise ArgumentError,
              "roadmap frontmatter #{key} must be a string (#{path}), got: #{inspect(other)}"

      :error ->
        raise ArgumentError, "roadmap frontmatter missing #{key} (#{path})"
    end
  end

  # yaml_elixir hands dates over as ISO strings (probed — quoted or
  # not), the blog loader's normalize_date stance.
  defp fetch_date!(attrs, key, path) do
    case Map.fetch(attrs, key) do
      {:ok, value} when is_binary(value) ->
        case Date.from_iso8601(value) do
          {:ok, date} ->
            date

          {:error, _reason} ->
            raise ArgumentError,
                  "roadmap frontmatter #{key} must be an ISO date (#{path}), got: #{inspect(value)}"
        end

      {:ok, other} ->
        raise ArgumentError,
              "roadmap frontmatter #{key} must be an ISO date (#{path}), got: #{inspect(other)}"

      :error ->
        raise ArgumentError, "roadmap frontmatter missing #{key} (#{path})"
    end
  end
end
