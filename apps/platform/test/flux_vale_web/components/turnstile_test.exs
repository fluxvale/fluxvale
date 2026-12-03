defmodule FluxValeWeb.Components.TurnstileTest do
  @moduledoc """
  The sign-in form widget component's render contract (#967): it hides
  itself entirely when no site key is configured (the SiteAnalytics
  pattern) and renders the loader, the ignored container, and the
  hidden token input when one is. Config is read at render time, so
  each test stubs the `:turnstile` app env with capture-and-restore.
  """

  # async: false — the render tests mutate the global :turnstile app
  # env (read at render time by the component); it must not race
  # sibling modules that read the same key.
  use FluxValeWeb.ConnCase, async: false

  describe "the sign-in form's widget" do
    test "renders nothing at all while unconfigured", %{conn: conn} do
      stub_turnstile(site_key: "")

      html = html_response(get(conn, ~p"/sign-in"), 200)

      refute html =~ "turnstile-widget"
      refute html =~ "challenges.cloudflare.com"
      refute html =~ "cf-turnstile-response"
    end

    test "renders the loader, the container, and the hidden token input", %{conn: conn} do
      stub_turnstile(site_key: "1x00000000000000000000AA")

      html = html_response(get(conn, ~p"/sign-in"), 200)

      assert html =~
               ~s(src="https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit")

      assert html =~ "turnstile-widget"
      assert html =~ "cf-turnstile-response"
    end
  end

  # Sets :turnstile for the current test and restores whatever came
  # before (the stub_build_sha shape) — assertions own their
  # preconditions.
  defp stub_turnstile(value) do
    previous = Application.get_env(:flux_vale, :turnstile)

    Application.put_env(:flux_vale, :turnstile, value)

    on_exit(fn -> Application.put_env(:flux_vale, :turnstile, previous) end)
  end
end
