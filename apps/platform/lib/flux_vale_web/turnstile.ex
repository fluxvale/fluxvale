defmodule FluxValeWeb.Turnstile do
  @moduledoc """
  Cloudflare Turnstile verification for the email sign-in form (#967).

  One answering module both transports will gate through — the
  sign-in LiveView's `request-code` event and the native
  `SignInController.create/2` POST: each calls `verify/1` with the
  form's `cf-turnstile-response` BEFORE `Identity.request_auth_code/1`,
  so a refused request never touches the mail path, the resend
  throttle, or the database.

  Fail closed by decision (#967): when siteverify cannot be reached,
  the form refuses and asks for a retry — no code is stored or sent.
  Both refusal reasons (a token that does not verify, a check that
  did not answer) share one visitor-facing sentence, `refusal_copy/0`.

  Config is Application env under `:turnstile` (`site_key`,
  `secret_key`), read at call time. Dormant in this slice: nothing
  calls it until the form slice wires both transports.
  """

  # A stalled siteverify must not hold the submit open: connect, the
  # response as a whole, and each socket read are all bounded to 5s
  # (Finch checks the total between reads, so a stalled stream can
  # overshoot by one read), and the remedy is the visitor's retry,
  # never an automatic resend.
  @receive_timeout_ms 5_000

  @verify_url "https://challenges.cloudflare.com/turnstile/v0/siteverify"

  @refusal_copy "We couldn't verify the form. Please wait a moment and try again."

  @doc """
  True when a site key is present and non-blank — the creds-present
  predicate (nil or `""` is the unconfigured shape). The widget
  component that will render the tag hides itself when this is false.
  """
  @spec configured?() :: boolean()
  def configured? do
    env = Application.get_env(:flux_vale, :turnstile, [])
    present?(env[:site_key])
  end

  @doc """
  Verifies the form's `cf-turnstile-response` token with Cloudflare's
  siteverify endpoint.

      * blank or missing token → `{:error, :invalid}`, no network call
      * siteverify `success: true` → `:ok`
      * any other 200 → `{:error, :invalid}` (bad, expired, spent, or
        wrong-secret token — the visitor cannot act on the difference)
      * non-200 or transport error → `{:error, :unreachable}` — fail
        closed

  Runs before `Identity.request_auth_code/1` at every gate: a refused
  request sends no mail.
  """
  @spec verify(term()) :: :ok | {:error, :invalid | :unreachable}
  def verify(token) when is_binary(token) and token != "" do
    env = Application.get_env(:flux_vale, :turnstile, [])
    secret = env[:secret_key]

    req =
      Req.new(
        connect_options: [timeout: @receive_timeout_ms],
        receive_timeout: @receive_timeout_ms,
        request_timeout: @receive_timeout_ms,
        retry: false
      )

    form = [{"secret", secret}, {"response", token}]

    result = Req.post(req, url: @verify_url, form: form)

    verdict(result)
  end

  # A blank or missing token is invalid on its face — no network call.
  def verify(_blank), do: {:error, :invalid}

  @doc """
  The one sentence both transports flash on a refused submit — the
  shared copy seam, so the two surfaces cannot drift (#967).
  """
  @spec refusal_copy() :: String.t()
  def refusal_copy, do: @refusal_copy

  # The wire translation: `success: true` answered yes; any other 200
  # answered no (the visitor cannot act on which kind of no); a
  # non-200 or transport failure never answered at all, which refuses
  # closed (#967).
  defp verdict(result) do
    case result do
      {:ok, %{status: 200, body: %{"success" => true}}} -> :ok
      {:ok, %{status: 200}} -> {:error, :invalid}
      {:ok, %{status: _status}} -> {:error, :unreachable}
      {:error, _exception} -> {:error, :unreachable}
    end
  end

  defp present?(value), do: is_binary(value) and value != ""
end
