defmodule FluxValeWeb.Plugs.RouteNoindex do
  @moduledoc """
  #962: the auth/form routes are crawler dead ends — sign-in and its
  code step, invite acceptance, the feedback composer, and the two
  OAuth consent surfaces render forms, not content. `Plugs.SeoNoindex`
  already noindexes every NON-canonical host; this plug noindexes the
  routes themselves, ON the canonical host too (both signals on both
  hosts — one rule, never a fork).

  Applied via router scopes, so it lands on the initial HTTP response
  for controller AND LiveView routes: the `X-Robots-Tag: noindex,
  nofollow` header plus the `:robots_noindex` assign the root layout's
  seo tags render as `<meta name="robots">`.
  """

  import Plug.Conn

  @doc false
  @spec init(keyword()) :: keyword()
  def init(opts), do: opts

  @doc "Marks every response from these routes noindex, on every host."
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(%Plug.Conn{} = conn, _opts) do
    conn
    |> put_resp_header("x-robots-tag", "noindex, nofollow")
    |> assign(:robots_noindex, true)
  end
end
