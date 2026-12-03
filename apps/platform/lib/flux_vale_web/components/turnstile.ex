defmodule FluxValeWeb.Components.Turnstile do
  @moduledoc """
  The email sign-in form's Cloudflare Turnstile widget (#967).

  Renders nothing at all when no site key is configured
  (`FluxValeWeb.Turnstile.configured?/0` answers, the SiteAnalytics
  hide-when-unconfigured pattern). When configured, it renders
  Cloudflare's api.js loader and the widget container inside the email
  form. The hidden `cf-turnstile-response` input sits inside the
  `phx-update="ignore"` container, so patches never touch it while it
  stays a real form field in the DOM: both the connected phx-submit
  serialization and the native POST body carry the token to the
  transport's `FluxValeWeb.Turnstile.verify/1` check.
  """

  use FluxValeWeb, :html

  alias FluxValeWeb.Turnstile

  @doc """
  The widget, rendered inside the email form between the invitation
  hint and the Send code button. The site key is read at render time
  from the `:turnstile` app env (runtime config, never compile-time).
  """
  @spec turnstile(map()) :: Phoenix.LiveView.Rendered.t()
  def turnstile(assigns) do
    config = Application.get_env(:flux_vale, :turnstile, [])

    assigns =
      assign(assigns, site_key: config[:site_key], configured?: Turnstile.configured?())

    ~H"""
    <%= if @configured? do %>
      <%!-- RECORDED DEVIATION from the app.js-bundle-only rule
      (apps/platform/AGENTS.md, JS and CSS guidelines): Cloudflare's
      widget can only load from challenges.cloudflare.com itself, so
      the api.js tag cannot ride the bundle, and the container must
      render nothing at all when no site key is configured. The #576
      Umami tracker is the one sanctioned external script tag, this is
      the second. --%>
      <script src="https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit" async defer>
      </script>
      <div id="turnstile-widget" phx-hook="Turnstile" phx-update="ignore" data-sitekey={@site_key}>
        <input type="hidden" name="cf-turnstile-response" value="" />
      </div>
    <% end %>
    """
  end
end
