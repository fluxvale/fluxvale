defmodule FluxValeWeb.AgentDocsController do
  @moduledoc """
  `GET /docs/agents` (#765): the impersonal public guide to the agent
  setup — prose and pointers, no prompt and no client snippets (#817).
  The full handoff renders only on the signed-in surfaces: the
  `/agent` panel and the dashboard's first-run modal, both from
  `FluxValeWeb.AgentPrompt`. Signed-in readers get a link to the
  panel; anonymous readers get the account door,
  `/sign-in?return_to=/agent`. Never a 404.

  A literal route before `/docs/:section`: "agents" is a page, not a
  docs section. The regular docs sidebar rides along for the way back.
  """

  use FluxValeWeb, :controller

  alias FluxVale.Docs
  alias FluxValeWeb.ReturnPath
  alias FluxValeWeb.Seo

  # The agents guide's card (#962) — declared once, read by the
  # og-images contract test.
  @og_image "/images/og/docs-agents.png"

  @doc "The agents guide card's path (#962)."
  @spec og_image() :: String.t()
  def og_image, do: @og_image

  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, _params) do
    Docs.maybe_hot_reload()

    conn
    |> assign(:page_title, "Set up with your agent · FluxVale Docs")
    |> assign(:page_description, "One prompt that finishes a FluxVale setup over MCP.")
    |> assign(:canonical_path, "/docs/agents")
    |> assign(:og_image_path, @og_image)
    |> assign(:sections, Docs.sections_with_pages())
    |> assign(:sign_in_path, ReturnPath.sign_in_path(~p"/agent"))
    |> assign(
      :breadcrumb_json_ld,
      breadcrumb_json_ld([
        {"Home", "/"},
        {"Docs", "/docs"},
        {"Set up with your agent", "/docs/agents"}
      ])
    )
    |> render(:show)
  end

  # #962: the agents guide's BreadcrumbList — the audit script expects
  # one on every /docs* URL. Same shape the docs pages emit: Home >
  # Docs > this page, the page itself last, named by its H1 (the
  # visible crumb above renders "Docs / Agent setup").
  defp breadcrumb_json_ld(items) do
    origin = Seo.canonical_origin()

    list_items =
      items
      |> Enum.with_index(1)
      |> Enum.map(fn {{name, path}, position} ->
        %{
          "@type" => "ListItem",
          "position" => position,
          "name" => name,
          "item" => origin <> path
        }
      end)

    Jason.encode!(
      %{
        "@context" => "https://schema.org",
        "@type" => "BreadcrumbList",
        "itemListElement" => list_items
      },
      escape: :html_safe
    )
  end
end
