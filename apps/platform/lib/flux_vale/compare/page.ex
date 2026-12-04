defmodule FluxVale.Compare.Page do
  @moduledoc """
  One compiled comparison page (ADR-0044 Am. 3): frontmatter fields
  plus the boot-time render products — the prose HTML (rendered once
  through `FluxVale.Markdown`) and the FAQ items split out of the body.
  The feature table is frontmatter data, not markdown. Built by
  `FluxVale.Compare.Loader`; consumers read it through
  `FluxVale.Compare`.
  """

  @enforce_keys [
    :title,
    :description,
    :slug,
    :left_name,
    :left_url,
    :right_name,
    :right_url,
    :verified,
    :sources,
    :feature_table,
    :further_reading,
    :body_html,
    :faq,
    :source_path
  ]

  defstruct @enforce_keys

  @type source :: %{required(String.t()) => String.t()}
  @type faq_item :: %{question: String.t(), answer_html: String.t(), answer_text: String.t()}

  @type t :: %__MODULE__{
          title: String.t(),
          description: String.t(),
          slug: String.t(),
          left_name: String.t(),
          left_url: String.t(),
          right_name: String.t(),
          right_url: String.t(),
          verified: Date.t(),
          sources: [source()],
          feature_table: [source()],
          further_reading: [source()],
          body_html: String.t(),
          faq: [faq_item()],
          source_path: Path.t()
        }
end
