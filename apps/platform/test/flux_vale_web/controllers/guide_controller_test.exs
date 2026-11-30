defmodule FluxValeWeb.GuideControllerTest do
  @moduledoc false

  # The sign-in-with-Pocket ID guide (#511): anonymous-OK like the
  # policies. The load-bearing wording is asserted — the honest-copy
  # weights first (always-on identity, destroy-means-identity-loss),
  # then the per-app wiring and the pinned callback paths (mirroring
  # the catalog seed's oidc_callback_path values, so the two ends
  # cannot drift apart silently).

  use FluxValeWeb.ConnCase, async: true

  describe "GET /guides/sign-in-with-pocket-id" do
    test "walks the wiring for anonymous visitors", %{conn: conn} do
      conn = get(conn, ~p"/guides/sign-in-with-pocket-id")
      html = html_response(conn, 200)
      flat = String.replace(html, ~r/\s+/, " ")

      assert html =~ "Sign in with Pocket ID"
      assert html =~ "What this gives you"

      # Deploy order: the env-configured apps need the client first.
      # ActualBudget wires after its first open, so its order is
      # loose.
      assert html =~ "Deploy Pocket ID first"
      assert flat =~ "Vaultwarden and Vikunja read their provider settings"
      assert flat =~ "redeploying it with the values"
      assert flat =~ "ActualBudget wires after its first open"

      # The issuer must be reachable from app containers — keep it
      # public.
      assert html =~ "from the app's container"
    end

    test "states the always-on weight where sizing is discussed", %{conn: conn} do
      conn = get(conn, ~p"/guides/sign-in-with-pocket-id")
      html = html_response(conn, 200)
      flat = String.replace(html, ~r/\s+/, " ")

      assert html =~ "Keep Pocket ID awake"
      assert flat =~ "Run the identity instance always-on"
      # The sleeping failure mode, named plainly, with its blast radius.
      assert flat =~ "error with a retry hint"
      assert flat =~ "every app that points at it fails with them"
    end

    test "states the destroy weight and the recovery materials", %{conn: conn} do
      conn = get(conn, ~p"/guides/sign-in-with-pocket-id")
      html = html_response(conn, 200)
      flat = String.replace(html, ~r/\s+/, " ")

      assert html =~ ~s(data-testid="destroy-loses-identities")
      assert flat =~ "The identities it holds are lost with it"
      # The recovery materials, named: backup password + encryption key.
      assert flat =~ "the backup password and"
      assert flat =~ "the encryption key you chose at deploy"
    end

    test "carries the six apps and their pinned callback paths", %{conn: conn} do
      conn = get(conn, ~p"/guides/sign-in-with-pocket-id")
      html = html_response(conn, 200)

      assert html =~ "Forgejo"
      assert html =~ "Kavita"
      assert html =~ "Vaultwarden"
      assert html =~ "ActualBudget"
      assert html =~ "Memos"
      assert html =~ "Vikunja"

      # The same values the catalog seed pins (catalog_seed_test's
      # #511 test) — a doc that drifts from the data is a lie.
      assert html =~ "/user/oauth2/PocketID/callback"
      assert html =~ "/signin-oidc"
      assert html =~ "/identity/connect/oidc-signin"
      assert html =~ "/openid/callback"
      assert html =~ "/auth/callback"
      assert html =~ "/auth/openid/pocketid"
    end

    test "carries the honest per-app notes", %{conn: conn} do
      conn = get(conn, ~p"/guides/sign-in-with-pocket-id")
      html = html_response(conn, 200)
      flat = String.replace(html, ~r/\s+/, " ")

      # Forgejo: the auth source name is part of the callback path.
      assert flat =~ "Name it PocketID, because the name is part of the callback path"
      # Kavita: the optional logout callback, the catalog comment's claim,
      # and PKCE on (the ASP.NET default its client rides).
      assert flat =~ "/signout-callback-oidc as the client's logout callback"
      assert flat =~ "For the Kavita client in Pocket ID, turn on PKCE"
      # Vaultwarden: master password + the second-passkey circularity,
      # and PKCE stated without contradiction (the client side is the
      # opt-in, Vaultwarden's own default matches it).
      assert flat =~ "The master password still unlocks the vault"
      assert flat =~ "second passkey for Pocket ID somewhere outside Vaultwarden"
      assert flat =~ "Vaultwarden uses PKCE by default"
      refute flat =~ "PKCE is on by default on both ends"
      # ActualBudget: the first open and its server password claim
      # the instance, the wiring refuses before that, and the first
      # Pocket ID sign-in creates the admin account. The stale
      # deploy-form discovery-URL claim (the catalog refuses the key
      # since #521) stays gone.
      assert flat =~ "Open ActualBudget once and set its server password"
      assert flat =~ "That first open claims the instance"
      assert flat =~ "the first Pocket ID sign-in creates an admin account"
      refute flat =~ "Set the discovery URL"
      # Memos: keep one admin password as the recovery path.
      assert flat =~ "Keep one admin password login as your recovery path"
      # PKCE per client: on for Vaultwarden, Kavita, and ActualBudget,
      # off for Vikunja (its client sends no challenge).
      assert flat =~ "Turn PKCE on for the Vaultwarden, Kavita, and ActualBudget clients"
      assert flat =~ "Leave it off for the Vikunja client"
      assert flat =~ "public URL with no trailing slash. It must match exactly"
      assert flat =~ "whatever the display name says"
      # The suite-wide posture: one local way in, platform sign-in
      # independent.
      assert flat =~ "Keep one local way in per app"
      assert flat =~ "never depends on Pocket ID"
    end

    test "links from the chrome footer beside the legal pages", %{conn: conn} do
      conn = get(conn, ~p"/guides/sign-in-with-pocket-id")
      html = html_response(conn, 200)

      assert html =~ ~s(data-testid="footer-guides")
      assert html =~ ~s(href="/guides/sign-in-with-pocket-id")
    end

    test "carries the SEO assigns the root layout renders", %{conn: conn} do
      conn = get(conn, ~p"/guides/sign-in-with-pocket-id")

      assert conn.assigns.page_title == "Sign in with Pocket ID · FluxVale"

      assert conn.assigns.page_description ==
               "One passkey identity for your app suite, wired app by app"

      assert conn.assigns.canonical_path == "/guides/sign-in-with-pocket-id"
    end

    test "the platform-flow section sits beside the manual path", %{conn: conn} do
      conn = get(conn, ~p"/guides/sign-in-with-pocket-id")
      html = html_response(conn, 200)
      flat = String.replace(html, ~r/\s+/, " ")

      assert html =~ "The automatic way"
      assert flat =~ "Sign in with your Pocket ID"
      assert html =~ "Settings → API keys"
      # The scope names all three covered apps (ActualBudget joined
      # the recipes).
      assert flat =~ "The automatic path currently covers Vaultwarden, Vikunja, and ActualBudget"
      # The deploy-form tick is scoped to the deploy-form apps, and
      # the card names ActualBudget's wire-after-first-open lane —
      # the wiring refuses pre-deploy until the app is claimed, so
      # no sentence may promise it the tick.
      assert flat =~ "on the configuration step for Vaultwarden and Vikunja"
      assert flat =~ "ActualBudget wires after its first open instead"
      # Five per-app sections stay manual, ActualBudget's walks the
      # automatic flow (there is no manual path for it on this
      # packaging).
      assert flat =~ "The per-app sections below cover all six"
      # The real card label on the Pocket ID instance page.
      assert flat =~ "Sign-in with Pocket ID"
      # The manual path stays.
      assert html =~ "Wire Vaultwarden"
    end
  end
end
