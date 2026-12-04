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
end
