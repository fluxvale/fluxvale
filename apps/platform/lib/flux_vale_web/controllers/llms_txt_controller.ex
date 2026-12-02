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

  alias FluxValeWeb.LlmsFullTxt
  alias FluxValeWeb.LlmsTxt

  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, _params) do
    text_resp(conn, LlmsTxt.build())
  end

  @spec full(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def full(conn, _params) do
    text_resp(conn, LlmsFullTxt.build())
  end

  defp text_resp(conn, body) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(200, body)
  end
end
