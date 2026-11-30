defmodule FluxVale.Infrastructure.Operations.ProbeInstanceClaim do
  @moduledoc """
  The claim probe for recipes that carry `claim_probe_path` (#938) —
  `GET <base_url><path>`, the app's own unauthenticated answer to "was
  this instance claimed?". ActualBudget's shape:
  `/account/needs-bootstrap` answers `{"status":"ok","data":
  {"bootstrapped":bool}}` (v26.11.0 `app-account.js`) — `bootstrapped`
  true = an auth row exists = the first open set the server password;
  false = the instance is still unclaimed, and wiring it would boot it
  OpenID-only, preempting the password claim (the lockout the guard
  exists for).

  Fail-closed: only a 200 carrying `data.bootstrapped == true` is
  `{:ok, :claimed}`; a 200 carrying false is `{:error, :unclaimed}`;
  everything else — transport failure, a non-200, an unparseable or
  differently-shaped body — is `{:error, :probe_failed}`. The caller
  (`ConnectPocketId`) refuses the wiring on every error arm.

  Pure data over `Req` (the Pocket ID ApiClient stance): no Ash, no
  cluster, no storage. Read-only and unauthenticated — the endpoint is
  public by upstream contract. Called only by `ConnectPocketId`, so it
  rides no domain delegate.
  """

  # Fail-closed means a slow answer is a failed probe, not a guessed
  # one — but the budget still bounds the caller's wait (the ApiClient's
  # 3s paste-probe posture, one size up: this probe runs before the
  # wiring's Pocket ID legs and the card waits on it synchronously).
  @timeout_milliseconds 5_000

  @spec call(String.t(), String.t()) ::
          {:ok, :claimed} | {:error, :unclaimed} | {:error, :probe_failed}
  def call(base_url, path) when is_binary(base_url) and is_binary(path) do
    req = new_req(base_url)

    case Req.get(req, url: path, receive_timeout: @timeout_milliseconds) do
      {:ok, %Req.Response{status: 200, body: %{"data" => %{"bootstrapped" => claimed}}}}
      when is_boolean(claimed) ->
        if claimed, do: {:ok, :claimed}, else: {:error, :unclaimed}

      _answered_or_failed ->
        {:error, :probe_failed}
    end
  end

  # The ApiClient's request shape: retry: false — Req's default
  # (:safe_transient) would retry a waking app's 503s with backoff, so
  # one "5s" probe could block the connect for ~20s; redirect: false —
  # a redirecting origin must not be followed off-origin (URI.merge on
  # a Location header is the same //host escape the recipe cast
  # refuses): a direct 200 from the instance is the only claimed
  # answer, so a 30x reads as probe_failed (fail-closed). The connect
  # options bound connection setup (receive_timeout bounds only the
  # response wait — CodeRabbit, #607).
  defp new_req(base_url) do
    Req.new(
      base_url: base_url,
      retry: false,
      redirect: false,
      connect_options: [timeout: @timeout_milliseconds]
    )
  end
end
