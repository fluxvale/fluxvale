defmodule FluxVale.Docs.Sections do
  @moduledoc """
  The public docs' fixed section list (ADR-0044 §1): the directories
  under `docs/public/`, in sidebar order, with the display copy the
  index page, section pages, and sidebar render. `FluxVale.Docs.Lint`
  validates the content tree against `keys/0` — a new section is a
  deliberate code change here, never a stray directory in the tree.
  """

  @type section :: %{
          key: String.t(),
          title: String.t(),
          description: String.t(),
          og_image: String.t()
        }

  # Each section's card (#962) — /images/og/docs-<key>.png, the family
  # the contract test pins beside DocsController's index card.
  @sections [
    %{
      key: "getting-started",
      title: "Getting started",
      description: "From invitation to your first running app.",
      og_image: "/images/og/docs-getting-started.png"
    },
    %{
      key: "guides",
      title: "Guides",
      description: "How the platform works, feature by feature.",
      og_image: "/images/og/docs-guides.png"
    },
    %{
      key: "billing",
      title: "Billing",
      description: "Your wallet: top-ups, balance thresholds, and reminders.",
      og_image: "/images/og/docs-billing.png"
    },
    %{
      key: "automation",
      title: "Automation",
      description: "Drive FluxVale from the terminal and from infrastructure code.",
      og_image: "/images/og/docs-automation.png"
    },
    %{
      key: "help",
      title: "Help",
      description: "Answers to common questions, and where to reach us.",
      og_image: "/images/og/docs-help.png"
    }
  ]

  @doc "The sections in sidebar order."
  @spec sections() :: [section()]
  def sections, do: @sections

  @doc "The section keys — the allowed directories under the content root."
  @spec keys() :: [String.t()]
  def keys, do: Enum.map(@sections, & &1.key)

  @doc "One section by key; `nil` when unknown."
  @spec get(String.t()) :: section() | nil
  def get(key), do: Enum.find(@sections, &(&1.key == key))
end
