defmodule FluxValeWeb.GuideRedirectController do
  @moduledoc """
  The hand-built guide's redirect contract (#993, ADR-0044 Am. 2): the
  sign-in-with-Pocket ID guide retired into the docs
  (`docs/public/guides/sign-in-with-pocket-id.md`), and the old address
  keeps working — a permanent 301 to its docs page, for every link and
  crawler still holding the old URL.

  No `:public_seo` and no `RouteNoindex` ride this route: a redirect
  is not a page, and a 301 must not carry a noindex signal.
  """

  use FluxValeWeb, :controller

  @doc "The guide's old address — its docs page, permanent (301)."
  @spec sign_in_with_pocket_id(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def sign_in_with_pocket_id(conn, _params) do
    # Phoenix's redirect/2 takes its status from the conn (no
    # :permanent option) — put_status makes the contract's 301 real.
    conn
    |> put_status(:moved_permanently)
    |> redirect(to: ~p"/docs/guides/sign-in-with-pocket-id")
  end
end
