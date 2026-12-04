defmodule FluxValeWeb.RoadmapHTML do
  @moduledoc """
  The roadmap page's one template (#980, ADR-00055) — the guides'
  one-cohesive-file shape.
  """

  use FluxValeWeb, :html

  embed_templates("roadmap_html/*")
end
