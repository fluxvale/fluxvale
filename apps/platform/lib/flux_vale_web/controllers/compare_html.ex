defmodule FluxValeWeb.CompareHTML do
  @moduledoc """
  Templates for the public comparison pages (#992, ADR-0044 Am. 3):
  the `/compare` index (the Umami index shape) and the page template
  built after the Umami reference, section by section — crumb, hero,
  feature table, verified line, prose, FAQ, further reading, pills,
  closing band. The shared pieces live in
  `FluxValeWeb.ComparePageComponents`.
  """

  use FluxValeWeb, :html

  alias FluxVale.Compare
  alias FluxValeWeb.ComparePageComponents

  embed_templates("compare_html/*")

  # The index row's pair label — the same composition the show page's
  # crumb grounds its BreadcrumbList with.
  defp pair_label(page) do
    gettext("%{left} vs %{right}", left: page.left_name, right: page.right_name)
  end

  # The "Also compare" pills: {label, href} per OTHER comparison page,
  # derived from the loader. While fewer than two other pages exist,
  # the pills link the /compare index instead of a page set that is
  # not there yet — the spec's rule for the young lane.
  defp pill_links(page, pages) do
    others = Enum.reject(pages, &(&1.slug == page.slug))

    target = if length(others) >= 2, do: :pages, else: :index

    Enum.map(others, fn other ->
      {gettext("vs %{name}", name: other.right_name), pill_href(target, other.slug)}
    end)
  end

  defp pill_href(:pages, slug), do: "/compare/#{slug}"
  defp pill_href(:index, _slug), do: "/compare"
end
