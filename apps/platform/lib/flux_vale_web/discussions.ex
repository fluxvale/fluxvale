defmodule FluxValeWeb.Discussions do
  @moduledoc """
  The feedback destination's single seam (#980, ADR-00055): GitHub
  Discussions on the public product repo. The redirect controller, the
  header links (both chromes), and the mobile fold's row read this one
  function, so the URL cannot fork between surfaces. The public docs
  (markdown, outside the app) hardcode the same URL.

  The redirect contract (ADR-00055, pinned by the router and its
  tests): `/feedback` and `/feedback/new` 301 here, `/feedback/:slug`
  answers 410 Gone.
  """

  @spec url() :: String.t()
  def url, do: "https://github.com/fluxvale/fluxvale/discussions"
end
