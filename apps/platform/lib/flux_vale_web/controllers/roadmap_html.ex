defmodule FluxValeWeb.RoadmapHTML do
  @moduledoc """
  The roadmap page's one template (#980, ADR-00055) — one cohesive
  file per page, so copy tweaks are a single-template edit.
  """

  use FluxValeWeb, :html

  embed_templates("roadmap_html/*")
end
