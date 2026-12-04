defmodule FluxValeWeb.FeedbackRedirectController do
  @moduledoc """
  The retired board's redirect contract (#980, ADR-00055): `/feedback`
  and `/feedback/new` 301 to GitHub Discussions (feedback's new home),
  `/feedback/:slug` answers 410 Gone — a post URL has no off-site
  equivalent to point at. The board's own controller, HTML, and
  LiveViews stay in the tree for the post-launch cleanup; these routes
  shadow them.

  No `:public_seo` and no `RouteNoindex` ride these routes: a redirect
  is not a page, and a 301 must not carry a noindex signal.
  """

  use FluxValeWeb, :controller

  @doc "Feedback's home — the Discussions seam, permanent (301)."
  @spec discussions(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def discussions(conn, _params) do
    # Phoenix's redirect/2 takes its status from the conn (no
    # :permanent option) — put_status makes the contract's 301 real.
    conn
    |> put_status(:moved_permanently)
    |> redirect(external: FluxValeWeb.Discussions.url())
  end

  @doc "The old post-page shape: closed, with the door named."
  @spec gone(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def gone(conn, _params) do
    # A bare 410 body, not a layout render: an error-shaped page with
    # no chrome to resolve and no SEO assigns to leak. Plain
    # punctuation, no dates, the one link that replaces the page.
    html = """
    <!doctype html>
    <html lang="en">
      <head>
        <meta charset="utf-8">
        <title>Gone · FluxVale</title>
      </head>
      <body>
        <p>
          #{gettext("This feedback board has closed. Feedback now lives on")}
          <a href="#{FluxValeWeb.Discussions.url()}">#{gettext("GitHub Discussions")}</a>.
        </p>
      </body>
    </html>
    """

    conn
    |> put_resp_content_type("text/html")
    |> send_resp(:gone, html)
  end
end
