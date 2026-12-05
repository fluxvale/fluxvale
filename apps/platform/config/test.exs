import Config
config :flux_vale, token_signing_secret: "fQ9tibmTqr1r2HdqiKrkOofKnY6OQDNK"
config :bcrypt_elixir, log_rounds: 1
config :ash, disable_async?: true

# #996: the wallet events ride Ash's native emission — queued when an
# Ash-started transaction is open, flushed at the outermost commit,
# emitted immediately otherwise. The one shape where a posting's
# notification is NOT delivered — a bare caller-managed Ecto transaction
# with no Ash transaction anywhere (DebitWallet/ReverseEntry's own lock
# transactions) — is test-only: every production caller is bare or inside
# an Ash action's transaction. The settle/reverse suites drive that
# test-only shape directly, so the default :warn would bury the suite
# output. The delivery contract stays positively pinned
# (assert_received in ledger_entry_pub_sub_test) — this only silences
# the documented non-delivery's warning.
config :ash, :missed_notifications, :ignore

# #765: the agent handoff's auth copy is pinned to the PAT shape so the
# PAT fixture stays meaningful; the OAuth cases set the mode explicitly
# and restore. A stray MCP_AUTH_MODE in the shell must not flip the suite.
config :flux_vale, mcp_auth_mode: :pat

# Cache-off (#26): every test reads the access_rules table directly —
# instantly consistent, and no test ever reads through the cache process
# (which sits outside the SQL sandbox). The cache has its own dedicated
# test with the TTL enabled per-case.
config :flux_vale, access_rules_cache_ttl_seconds: 0

# Wake-stat cache-off (#232), same posture as above: specs see their own
# telemetry emissions on the next read. The TTL cache itself has a
# dedicated test with the TTL raised per-case.
config :flux_vale, wake_stats_ttl_seconds: 0

# Smoke-run cache-off (#702), same posture as WakeStats: specs see their
# own stub responses. The TTL cache itself has a dedicated test with the
# TTL raised per-case. The Req.Test plug is the suite-wide hermetic seam —
# an un-stubbed call answers unreachable (the fetch wrapper), never network.
config :flux_vale, smoke_runs_ttl_seconds: 0
config :flux_vale, :smoke_runs_req_options, plug: {Req.Test, :smoke_runs}

# Turnstile (#967): the same public dummy pair as dev. The suite never
# calls Cloudflare: call-site suites stub Turnstile.verify/1 and the
# module's own suite stubs Req beneath it.
config :flux_vale, :turnstile,
  site_key: "1x00000000000000000000AA",
  secret_key: "1x0000000000000000000000000000000AA"

# PromEx off in test (#98) — runtime.exs would otherwise honor a stray
# PROMEX_ENABLED in the shell; no test starts the metrics tree.
config :flux_vale, :prom_ex_enabled, false

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :flux_vale, FluxVale.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "flux_vale_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :flux_vale, FluxValeWeb.Endpoint,
  # #642 plan §6: the Google OIDC redirect URI derives from the
  # endpoint's own :url — deliberately the dev-shape origin (nothing
  # listens in test, server: false; only the round trip's
  # consistency matters).
  url: [host: "localhost", port: 4000],
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "lFp+naePZvFguRNIJ3gkEqmbbbm8si/dA5t8la7Ojp733r2Al06iwWrUv+aRrgA7",
  server: false

# In test we don't send emails
config :flux_vale, FluxVale.Mailer, adapter: Swoosh.Adapters.Test

# Oban: run enqueued jobs inline during tests — the testing engine needs
# no jobs table and cron never fires inside a test run (v1's posture)
config :flux_vale, Oban, testing: :inline

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# The gated TestInbox (#22) — enabled so the recipient-split and endpoint
# tests exercise the real config; the Swoosh.Test adapter stays the
# configured delivery path for non-test-account mail.
config :flux_vale, :test_inbox, enabled: true

# The storybook (#178) — on in test so the gate's allow-path and the
# route are exercised (see storybook plug/route tests).
config :flux_vale, :storybook_enabled, true

# ADR-0039: access gateway namespace config
config :flux_vale, :access_gateway, namespace: "fluxvale-access"

# #360 slice 3: tiny hammer limits for the rate-limit suites — the
# window is a full day so every request in a test run floors into the
# same window (unless the suite crosses UTC midnight — a millisecond
# straddle the hammer tests accept); rollover is exercised by
# backdating window rows, never by sleeping. The meter rides BEFORE
# the gates, so PAT-authenticated denials (401/403) consume the
# window too. max sits ONE above the suite's worst non-hammer
# per-token call count (the /api/v1 route suites ride 4 on one
# token; the rate-limit/audit hammer suites trip it on purpose) —
# any suite growing past it re-trips here on purpose. Defaults
# (60s / 300) live in the plug.
config :flux_vale, FluxValeWeb.Plugs.ApiRateLimit,
  window_seconds: 86_400,
  max_requests: 5

# #642: the Google hops' per-IP throttle — the same day-long-window
# posture as ApiRateLimit above: every suite request floors into one
# bucket, the controller suite isolates per-test remote IPs, and the
# throttle case overrides both knobs per-test (config
# capture-and-restore). Defaults (60s / 10) live in the module.
config :flux_vale, FluxValeWeb.Plugs.GoogleRateLimit,
  window_seconds: 86_400,
  max_requests: 50

# #766: the OAuth endpoints' per-IP windows — day-long buckets like the
# two above, wide enough that ordinary suites never trip them; the
# throttle cases override per-test (config capture-and-restore).
config :flux_vale, FluxValeWeb.Plugs.OAuthRateLimit,
  max_rows: 10_000,
  buckets: %{
    register: [window_seconds: 86_400, max_requests: 100],
    authorize: [window_seconds: 86_400, max_requests: 100],
    token: [window_seconds: 86_400, max_requests: 100],
    revoke: [window_seconds: 86_400, max_requests: 100],
    device_code: [window_seconds: 86_400, max_requests: 100],
    device_poll: [window_seconds: 86_400, max_requests: 100]
  }
