defmodule FluxValeWeb.LlmsTxtController do
  @moduledoc """
  `GET /llms.txt` and `GET /llms-full.txt` (#962): the machine-readable
  entry points. `/llms.txt` is the site map AND the quickstart — the
  agent setup prompt verbatim, then the curated link map, everything
  generated from the loaders (`FluxValeWeb.LlmsTxt`). `/llms-full.txt`
  is the complete docs corpus (`FluxValeWeb.LlmsFullTxt`). The public
  `/docs/agents` page is the impersonal guide beside them (#817).

  Plain text, no layout, no session. The noindex plug still rides so a
  staging copy advertises itself as non-canonical.
  """

  use FluxValeWeb, :controller

  alias FluxVale.Blog
  alias FluxVale.Compare
  alias FluxVale.Docs
  alias FluxValeWeb.LlmsFullTxt
  alias FluxValeWeb.LlmsTxt

  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, _params) do
    reload_loaders()
    text_resp(conn, LlmsTxt.build())
  end

  @spec full(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def full(conn, _params) do
    reload_loaders()
    text_resp(conn, LlmsFullTxt.build())
  end

  # Dev hot reload rides here too (the sitemap's own review finding,
  # #326): without it /llms.txt and /llms-full.txt serve stale docs and
  # blog content until another docs/blog route is hit. No-op in
  # test/prod. The compare tree rides beside them (#992).
  defp reload_loaders do
    Docs.maybe_hot_reload()
    Blog.maybe_hot_reload()
    Compare.maybe_hot_reload()
  end

  defp text_resp(conn, body) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(200, body)
  end
end
