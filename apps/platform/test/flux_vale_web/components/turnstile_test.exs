defmodule FluxValeWeb.Components.TurnstileTest do
  @moduledoc """
  The sign-in form widget component's render contract (#967): it hides
  itself entirely when no site key is configured (the SiteAnalytics
  pattern) and renders the loader, the ignored container, and the
  hidden token input when one is. Config is read at render time, so
  each test stubs the `:turnstile` app env with capture-and-restore.
  """

  # async: false, the render tests mutate the global :turnstile app
  # env (read at render time by the component). It must not race
  # sibling modules that read the same key.
  use FluxValeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  describe "the sign-in form's widget" do
    test "renders nothing at all while unconfigured", %{conn: conn} do
      stub_turnstile(site_key: "")

      {:ok, view, _html} = live(conn, ~p"/sign-in")

      refute has_element?(view, "#turnstile-widget")
      refute has_element?(view, "script[src*='challenges.cloudflare.com']")
      refute has_element?(view, "input[name='cf-turnstile-response']")
    end

    test "renders the loader, the container, and the hidden token input", %{conn: conn} do
      stub_turnstile(site_key: "1x00000000000000000000AA")

      {:ok, view, _html} = live(conn, ~p"/sign-in")

      # The loader attributes: the explicit-render api.js, async
      assert has_element?(view, "script[src*='challenges.cloudflare.com/turnstile/v0/api.js']")
      # The container rides the patch-protection contract (phx-update
      # ignore) and owns the token input as a real form field
      assert has_element?(view, "#turnstile-widget[phx-update='ignore']")
      assert has_element?(view, "#turnstile-widget input[name='cf-turnstile-response']")
    end
  end

  # Sets :turnstile for the current test and restores whatever came
  # before (the stub_build_sha shape), assertions own their
  # preconditions.
  defp stub_turnstile(value) do
    previous = Application.get_env(:flux_vale, :turnstile)

    Application.put_env(:flux_vale, :turnstile, value)

    on_exit(fn -> Application.put_env(:flux_vale, :turnstile, previous) end)
  end
end
