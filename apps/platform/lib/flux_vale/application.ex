defmodule FluxVale.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  alias FluxVale.Blog.Loader

  @impl Application
  def start(_type, _args) do
    # AshOban.config/2 scans the ash domains for triggers and registers
    # their cron schedules into the base Oban config (v1's wiring, kept).
    ash_domains = Application.fetch_env!(:flux_vale, :ash_domains)
    oban_opts = Application.fetch_env!(:flux_vale, Oban)

    # Blog posts (ADR-00025 §1): lint + render markdown once and publish
    # to :persistent_term BEFORE the tree starts — no request can beat
    # the load (per-view cost is a term lookup) and a bad post stops the
    # boot instead of serving half-parsed (mix blog.lint catches it in
    # CI first; this is the deploy-time backstop).
    Loader.load!()

    # Public docs pages (ADR-0044 §3): the same boot semantics for the
    # docs tree (the synced docs/public copy in priv) — mix docs.lint
    # gates the source in CI, this is the deploy-time backstop.
    FluxVale.Docs.Loader.load!()

    # Comparison pages (ADR-0044 Am. 3): the same boot semantics for
    # the compare tree (the synced docs/compare copy in priv) —
    # mix compare.lint gates the source in CI, this is the
    # deploy-time backstop.
    FluxVale.Compare.Loader.load!()

    # The hand-written roadmap page (#980, ADR-00055): one markdown
    # file, the same boot semantics for one page — the sync script
    # gates the source, this is the deploy-time backstop.
    FluxVale.Roadmap.load!()

    # Request/query tracing handlers attach before anything serves
    # traffic (#98, ADR-0012 Am. 1).
    FluxVale.Observability.setup_instrumentation()

    # PostHog's error-tracking Logger handler (ADR-0049) — no-op unless
    # POSTHOG_API_KEY armed it in runtime.exs.
    FluxVale.Observability.setup_posthog()

    # Business-counter zero-seed — sibling AFTER the PromEx
    # child (handlers attached by then): increase() must find
    # every closed-enum series already at 0 from boot.
    # PostHog supervision tree (ADR-0049) — env-gated, empty until
    # POSTHOG_API_KEY is set (runtime.exs).
    children =
      [
        FluxValeWeb.Telemetry
        # PromEx metrics tree — env-gated, empty in dev/test (#98)
      ] ++
        FluxVale.Observability.prom_ex_child() ++
        FluxVale.Observability.seed_business_counters_child() ++
        FluxVale.Observability.posthog_children() ++
        [
          FluxVale.Repo,
          # Job queue (must start after Repo) — janitor cron (#23) + Instance
          # triggers (#73)
          {Oban, AshOban.config(ash_domains, oban_opts)},
          {DNSCluster, query: Application.get_env(:flux_vale, :dns_cluster_query) || :ignore},
          {Phoenix.PubSub, name: FluxVale.PubSub},
          # AccessRules snapshot cache (#26) — lazy reads, no startup DB hit
          FluxVale.Ops.AccessRules.Cache,
          # Storage-expansion capability cache (#493) — the resize
          # guard's live allowVolumeExpansion probe, cached per cluster
          # (the process only owns the ETS table; probes run in callers).
          FluxVale.Infrastructure.Operations.StorageExpansion,
          # Tailscale OAuth access-token cache (#836 lane B) — same
          # class of child: the process only owns the ETS table;
          # exchanges run in callers (Mimic-process-local rule).
          FluxVale.Infrastructure.AccessProviders.Tailscale.TokenCache,
          # Edge activity debounce (#203, ADR-0036) — the beacon's
          # in-memory last-flush markers; DB state survives restarts.
          FluxVale.Edge.Activity,
          # Google sign-in per-IP throttle (#642, plan §3.2 D-abuse) —
          # the fixed-window counters for the two /auth/google hops, on
          # the shared FixedWindow engine since #510 (the module is the
          # source; the owner holds GoogleRateLimit.Windows).
          {FluxValeWeb.Plugs.FixedWindow, source: FluxValeWeb.Plugs.GoogleRateLimit},
          # #766: the OAuth endpoints' per-IP fixed windows, on the
          # shared FixedWindow engine since #510 (the owner holds the
          # OAuthRateLimit.Windows table; the module is the source).
          {FluxValeWeb.Plugs.FixedWindow, source: FluxValeWeb.Plugs.OAuthRateLimit},
          # Wake-time estimates for the catalog badge (#232) — reads the
          # live scrape, cached; {} while the metrics tree is down.
          FluxVale.Observability.WakeStats,
          # #702 smoke-run verdicts for the health console, cached.
          FluxVale.Observability.SmokeRuns,
          # Start a worker by calling: FluxVale.Worker.start_link(arg)
          # {FluxVale.Worker, arg},
          # Start to serve requests, typically the last entry
          FluxValeWeb.Endpoint,
          {AshAuthentication.Supervisor, [otp_app: :flux_vale]}
        ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: FluxVale.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl Application
  def config_change(changed, _new, removed) do
    FluxValeWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
