defmodule FluxValeWeb.ComparePageComponents do
  @moduledoc """
  The comparison page's shared pieces (#992), built once for the lane:
  the feature table (the public design system has no data table), the
  full-width closing band (the catalog's closing CTA is the centered
  idiom), the FAQ row (the catalog FAQ accordion's native
  details/summary idiom, mirrored for the compare item shape), and the
  link pill (the badge's outline shape, as a link). Layout rides
  Tailwind utilities; the lane's type block lives in compare.css.
  """

  use FluxValeWeb, :html

  @doc """
  The feature comparison table: a `rounded-panel` shell, `divide-y`
  rows, muted "Feature" header cell beside bold side names, group
  labels as small uppercase accent caption rows spanning the table,
  value cells carrying a green check, a red cross (`--danger` is
  text-only by design — an icon color, not a fill), or the short
  muted string. Value columns centered, thin separators, no zebra.
  """
  attr(:groups, :list, required: true, doc: "the page's feature_table groups")
  attr(:right_name, :string, required: true, doc: "the competitor's display name")
  attr(:right_slug, :string, required: true, doc: "the competitor's row key (= the slug)")

  @spec feature_table(map()) :: Phoenix.LiveView.Rendered.t()
  def feature_table(assigns) do
    ~H"""
    <div
      class="overflow-hidden rounded-panel border border-line bg-panel"
      data-testid="feature-table"
    >
      <table class="w-full text-sm">
        <caption class="sr-only">{gettext("Feature comparison")}</caption>
        <colgroup>
          <col class="w-[50%]" />
          <col class="w-[25%]" />
          <col class="w-[25%]" />
        </colgroup>
        <thead>
          <tr class="border-b border-line">
            <th scope="col" class="px-5 py-4 text-left text-sm font-normal text-ink-muted">
              {gettext("Feature")}
            </th>
            <th scope="col" class="px-5 py-4 text-center text-sm font-semibold text-ink">
              {gettext("FluxVale")}
            </th>
            <th scope="col" class="px-5 py-4 text-center text-sm font-semibold text-ink">
              {@right_name}
            </th>
          </tr>
        </thead>
        <%!-- One tbody per group: divide-y draws the thin separators
        between every row inside the group, the tbody's own border-t
        separates the groups, and the caption row (the eyebrow
        register: mono, uppercase, accent) spans the table first —
        the reference's uniform rhythm. --%>
        <tbody
          :for={group <- @groups}
          class="divide-y divide-line border-t border-line first:border-t-0"
        >
          <tr>
            <td colspan="3" class="px-5 pt-7 pb-3">
              <p class="eyebrow">{group["name"]}</p>
            </td>
          </tr>
          <tr :for={row <- group["rows"]}>
            <th
              scope="row"
              class="px-5 py-3.5 text-left text-sm font-normal text-ink [overflow-wrap:anywhere]"
            >
              {row["feature"]}
            </th>
            <.value_cell value={row["fluxvale"]} />
            <.value_cell value={row[@right_slug]} />
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  # One value cell: a green check, a red cross, or the short muted
  # string — the table row's fact (booleans map, strings ride). The
  # icons carry the visual fact, a screen-reader span carries the word.
  attr(:value, :any, required: true, doc: "a feature_table cell: boolean or short string")

  defp value_cell(assigns) do
    ~H"""
    <td class="px-5 py-3.5 text-center align-middle text-sm text-ink-muted">
      <span :if={@value == true} class="sr-only">{gettext("Yes")}</span>
      <.icon
        :if={@value == true}
        name="hero-check"
        class="mx-auto size-4 text-success"
      />
      <span :if={@value == false} class="sr-only">{gettext("No")}</span>
      <.icon
        :if={@value == false}
        name="hero-x-mark"
        class="mx-auto size-4 text-danger"
      />
      <span :if={is_binary(@value)} class="[overflow-wrap:anywhere]">{@value}</span>
    </td>
    """
  end

  @doc """
  One FAQ row — the catalog FAQ accordion's native details/summary
  idiom (zero JavaScript, keyboard native, crawlable closed), mirrored
  for the compare item shape: the answer is the compiled HTML the
  loader rendered, not a plain string.
  """
  attr(:item, :any, required: true, doc: "a FluxVale.Compare.Page faq item")

  @spec faq_row(map()) :: Phoenix.LiveView.Rendered.t()
  def faq_row(assigns) do
    ~H"""
    <details class="group">
      <summary class="flex cursor-pointer list-none items-center justify-between gap-4 px-5 py-4 text-sm font-medium text-ink outline-offset-2 outline-focus focus-visible:outline-2 transition-colors duration-(--motion-fast) hover:text-link [&::-webkit-details-marker]:hidden">
        <span class="min-w-0 [overflow-wrap:anywhere]">{@item.question}</span>
        <.icon
          name="hero-chevron-down"
          class="size-4 shrink-0 text-ink-subtle transition-transform duration-(--motion-base) ease-(--motion-ease-out) group-open:rotate-180"
        />
      </summary>
      <div class="faq-answer px-5 pb-5 text-sm leading-relaxed text-ink-muted">
        {raw(@item.answer_html)}
      </div>
    </details>
    """
  end

  @doc """
  The "Also compare" link pill — the badge's outline shape
  (`fv-badge`, rounded-full, border) as a link, sized up to the
  reference's pill row: comfortable padding, muted text.
  """
  attr(:href, :string, required: true, doc: "the pill's internal target")
  attr(:rest, :global, include: ~w(data-testid))
  slot(:inner_block, required: true)

  @spec link_pill(map()) :: Phoenix.LiveView.Rendered.t()
  def link_pill(assigns) do
    ~H"""
    <.link
      navigate={@href}
      class="fv-badge inline-flex items-center gap-1.5 rounded-full border border-line px-4 py-2 text-sm font-medium text-ink-muted outline-offset-2 outline-focus transition-colors duration-(--motion-fast) hover:border-line-strong hover:text-ink"
      {@rest}
    >
      {render_slot(@inner_block)}
    </.link>
    """
  end

  @doc """
  The full-width closing band — the catalog's closing_cta is the
  centered idiom; this is the lane's full-width surface band
  (`bg-panel`, the dark side's panel equivalent): the display line
  beside the filled Get started button, one measurable CTA.
  """
  attr(:heading, :string, required: true, doc: "the band's display line")

  @spec closing_band(map()) :: Phoenix.LiveView.Rendered.t()
  def closing_band(assigns) do
    ~H"""
    <section
      class="border-t border-line bg-panel"
      data-testid="closing-band"
    >
      <div class="mx-auto flex w-full max-w-4xl flex-wrap items-center justify-center gap-x-10 gap-y-6 px-6 py-16 sm:py-20">
        <p class="display text-center text-balance sm:text-left">{@heading}</p>
        <.button
          href="/sign-in"
          data-testid="band-get-started"
          data-umami-event="compare get started clicked"
        >
          {gettext("Get started")}
        </.button>
      </div>
    </section>
    """
  end
end
