defmodule FluxValeWeb.SignInController do
  @moduledoc """
  The native POST door for step 1 of passwordless sign-in (#219): the
  sign-in forms carry `action`/`method` fallbacks, so a visitor whose
  network blocks the WebSocket handshake — or whose browser runs no
  JavaScript — can request a code without ever reaching the LiveView.

  The endpoint is a thin transport shim: `Identity.request_auth_code/1`
  keeps every guarantee (format validation, the 60-second send throttle,
  the AccessRule gate, the delivery failure burn) and `AuthFlow` keeps
  the copy identical to the connected flow. On success the address rides
  the session — never a URL — to the code page, so the verify step can
  re-render without exposing the address in history, referrers, or logs.

  The verify step has no controller of its own: its form still POSTs to
  `SessionController`, which accepts the code where the connected flow
  accepts its minted token (the same session-write seam, #219).

  #967 closes the JavaScript-off door here too: the email POST carries
  a Cloudflare Turnstile token, and a browser that runs no JavaScript
  cannot produce one. Such a POST is refused with the shared retry
  copy and no mail sent. The WebSocket-blocked fallback keeps working,
  because page JavaScript runs and the widget produces the token the
  native POST carries. A refusal redirects back to the email step
  (PRG), so the fresh page carries a fresh widget and no reset event
  is needed on this transport.
  """

  use FluxValeWeb, :controller

  alias FluxVale.Identity
  alias FluxValeWeb.AuthFlow
  alias FluxValeWeb.ReturnPath
  alias FluxValeWeb.Turnstile

  @doc """
  Requests a sign-in code and lands on the code step. Failures flash the
  shared copy and return to the email form with the same `return_to`, so
  a retry never forgets the destination.
  """
  @spec create(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def create(conn, params) do
    raw = Map.get(params, "email", "")
    # A list/map-shaped param (repeated or indexed form key) is not an
    # address: answer it as malformed input instead of raising in
    # to_string — this endpoint is anonymous, so its crash surface is
    # anyone's to hit (SessionController's native-verify arm guards the
    # same shape on its own inputs).
    email = if is_binary(raw), do: raw, else: ""
    return_to = ReturnPath.safe(params["return_to"])

    # #967: the Turnstile check runs BEFORE the mail path, so a refused
    # POST never touches the identity operation, the resend throttle,
    # or the database.
    case Turnstile.verify(params["cf-turnstile-response"]) do
      :ok ->
        request_code(conn, email, return_to)

      {:error, _reason} ->
        conn
        |> put_flash(:error, Turnstile.refusal_copy())
        |> redirect(to: ReturnPath.sign_in_path(return_to))
    end
  end

  defp request_code(conn, email, return_to) do
    outcome = Identity.request_auth_code(email)

    case AuthFlow.request_outcome(outcome) do
      {:ok, message} ->
        conn
        |> put_session("sign_in_email", to_string(email))
        |> put_flash(:info, message)
        |> redirect(to: ReturnPath.code_path(return_to))

      {:error, message} ->
        conn
        |> put_flash(:error, message)
        |> redirect(to: ReturnPath.sign_in_path(return_to))
    end
  end
end
