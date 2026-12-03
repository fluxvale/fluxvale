defmodule FluxVale.Docs.Page do
  @moduledoc """
  One compiled public docs page (ADR-0044 §3): frontmatter fields plus
  the boot-time render products — the rendered HTML, a `faq: true`
  page's compiled FAQ items (`[]` on every other page, #962), and the
  raw markdown source (the `.md` route and `/llms-full.txt` serve the
  source, #962). Built by `FluxVale.Docs.Loader`; consumers read it
  through `FluxVale.Docs`.
  """

  @enforce_keys [
    :title,
    :description,
    :order,
    :slug,
    :section,
    :html,
    :faq,
    :source,
    :source_path
  ]

  defstruct @enforce_keys

  @type t :: %__MODULE__{
          title: String.t(),
          description: String.t(),
          order: integer(),
          slug: String.t(),
          section: String.t(),
          html: String.t(),
          faq: [%{question: String.t(), answer_html: String.t(), answer_text: String.t()}],
          source: String.t(),
          source_path: Path.t()
        }
end
