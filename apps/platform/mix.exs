defmodule FluxVale.MixProject do
  use Mix.Project

  def project do
    [
      app: :flux_vale,
      version: "0.1.0",
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      # Protocol consolidation is a release concern. With it on, every
      # :test build runs a post-consolidation recompile pass whose
      # embedded `defimpl Inspect` impls (one per `use Ash.Resource`)
      # warn "the Inspect protocol has already been consolidated … has
      # no effect" — non-fatally, but Elixir caches those diagnostics
      # in the compile manifest and REPLAYS them on later compiles of
      # the unchanged files, where `mix ci`'s --warnings-as-errors
      # compile makes the replay fatal. Hit on S9 (#351): a CI _build
      # whose manifest carried the cached diagnostics (the caching pass
      # had run there) plus a 6-file diff died the Platform job at the
      # compile step; a clean warm tree does NOT reproduce it — the
      # poison is the cached diagnostics, not warmth itself. With
      # consolidation off in :test the second pass never runs, so the
      # warnings are never emitted, never cached, never replayed;
      # releases (:prod — the Docker image and the release gate proof
      # leg) still consolidate.
      consolidate_protocols: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      # Release shape for the prod image (apps/platform/Dockerfile, #98):
      # unix executables only — the generator's .bat overlay wrappers are
      # dead weight in a linux container.
      releases: [
        # Release shape for the prod image (apps/platform/Dockerfile, #98):
        # unix executables only — the generator's .bat overlay wrappers are
        # dead weight in a linux container. keep Docs: the storybook (#178)
        # renders component @doc strings in production releases.
        flux_vale: [
          include_executables_for: [:unix],
          strip_beams: [keep: ["Docs"]]
        ]
      ],
      listeners: [Phoenix.CodeReloader],
      # coveralls.json task writes cover/excoveralls.json — what CI
      # uploads to Codecov (flag: platform, root codecov.yml)
      test_coverage: [tool: ExCoveralls],
      # v1 port: PLT in priv/plts (gitignored), exact-version CI cache key.
      # :mix joined with the blog lane — mix blog.lint is the app's
      # first Mix task, and without :mix in the PLT dialyzer can't see
      # Mix.shell/0 or the Mix.Task behaviour's callbacks.
      dialyzer: [
        plt_add_apps: [:ex_unit, :mix],
        plt_file: {:no_warn, "priv/plts/project.plt"},
        list_unused_filters: true
      ]
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {FluxVale.Application, []},
      # os_mon: LiveDashboard's OS Data page reads it (CPU/disk usage —
      # the Erlang app ships with the distribution; it only needs
      # starting). Without it the page renders empty.
      extra_applications: [:logger, :runtime_tools, :os_mon]
    ]
  end

  def cli do
    [
      # coveralls tasks need the env pinned here — excoveralls is
      # only: :test, so its @preferred_cli_env can't be read before
      # the dep loads (a dev-env `mix coveralls.json` dies with
      # "task could not be found")
      preferred_envs: [
        precommit: :test,
        ci: :test,
        coveralls: :test,
        "coveralls.detail": :test,
        "coveralls.json": :test,
        "coveralls.html": :test,
        "coveralls.post": :test,
        "coveralls.cobertura": :test
      ]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      # Every Hex dep is exact-pinned from mix.lock (codified in AGENTS.md):
      # bumps to behavior-bearing libraries — auth, policies, the linter that
      # gates CI — must be deliberate diffs, never a side effect of
      # deps.update. GitHub deps (heroicons) stay tag-pinned.
      # SimpleSat over Picosat: pure-Elixir SAT solver — picosat_elixir is a
      # C NIF that won't compile against musl (alpine dev image,
      # sys/unistd.h is a glibc-ism). Crux auto-selects SimpleSat when Picosat
      # isn't loaded. Revisit trigger: policy-SAT cost shows up in profiles —
      # then Picosat on a glibc base, deliberately.
      {:simple_sat, "0.1.4"},
      # ash was lock-only transitive; promoted to a direct pin so the
      # security-bump version is exact (the decimal/yaml_elixir precedent).
      {:ash, "3.39.0"},
      # lock-only transitive; promoted to a direct pin so the security-bump
      # version is exact (the ash precedent).
      {:db_connection, "2.10.3"},
      # EEF-CVE-2026-142372 (CRITICAL, evaluated Dec 9 2026): an
      # OAuth2/OIDC sign-in falls back to matching an account by its
      # upsert identity when the user lookup returns nothing. NOT
      # reachable here: no resource declares any AshAuthentication
      # strategy (User carries only tokens and the dormant
      # log_out_everywhere add-on), Google sign-in calls Assent's
      # OIDC directly and resolves through its own operation, there
      # is no identity_resource (no identity row exists to outlive a
      # user), the user resource has no destroy action, and its
      # primary read carries no pagination. Bumped 4.15.1 to 4.15.3
      # anyway (the fix release, requirements identical): the same
      # bump closes EEF-CVE-2026-139967 (MEDIUM, audit-log secrets,
      # no audit_log add-on here). Revisit trigger: any
      # oauth2/oidc/apple strategy adoption, the only way the
      # resolver path could go live.
      {:ash_authentication, "4.15.3"},
      # security floor: joken's requirement (assent's is optional)
      {:jose, "1.11.13"},
      # security floor: opentelemetry_exporter and prom_ex trees (assent's is optional)
      {:ssl_verify_fun, "1.1.9"},
      # OIDC client for Google sign-in (#642, ADR-0003 Am. 4): in the
      # lock all along as ash_authentication's hard dependency; the
      # direct exact pin makes our own use explicit (the ash/decimal/
      # yaml_elixir precedent). ID-token verification rides jose above.
      # HTTP rides the app's existing Req (Assent.HTTPAdapter.Req).
      #
      # EEF-CVE-2026-117656 (CRITICAL, evaluated Nov 9 2026): the flaw
      # lives in Assent.Strategy.Apple's form_post `user` param merging
      # over verified claims — NOT reachable here: our arm calls
      # Assent.Strategy.OIDC directly, and ash_authentication's Apple
      # strategy only activates via a declared `apple do` block, which
      # no resource in this app declares. Held at 0.2.13 also because
      # the 0.3.2 fix is outside AA 4.15.1's `> 0.2.0 and < 0.3.0`.
      # Revisit trigger: an AA bump that permits assent >= 0.3.2, or
      # any Apple strategy adoption (which is the only way the
      # vulnerable path could become live).
      {:assent, "0.2.13"},
      # Dev/test-only analysis tools (exact pins, same rule)
      {:dialyxir, "1.4.7", only: [:dev, :test], runtime: false},
      {:credo, "1.7.19", only: [:dev, :test], runtime: false},
      # Coverage: coveralls.json → CI uploads to Codecov (flag: platform)
      {:excoveralls, "0.18.5", only: :test},
      # Test mocking for Kubereq in k8s-client tests (v1's canonical pattern)
      {:mimic, "2.4.2", only: :test},
      {:open_api_spex, "3.22.4"},
      {:ash_json_api, "1.7.1"},
      {:ash_admin, "1.3.1"},
      {:ash_postgres, "2.15.2"},
      {:ash_phoenix, "2.3.25"},
      # Version history for audited resources (#645, ADR-0048) — one
      # row per mutation, actor-attributed. Ops first, the plan's A2-S1.
      {:ash_paper_trail, "0.8.1"},
      {:igniter, "0.8.5", only: [:dev, :test]},
      # EEF-CVE-2026-121807 (HIGH, evaluated Dec 11 2026): the socket
      # transports decode a whole client message and the decoded JSON
      # term is 8 to 11 times its wire size, so one message of about
      # 8 MB allocates about 300 MB. REACHABLE here, unlike the
      # ash_authentication advisory: the /live socket
      # (flux_vale_web/endpoint.ex) mounts both the WebSocket and
      # long-poll transports with no max_frame_size, and the transport
      # decode runs before any authentication, so an unauthenticated
      # client can exhaust memory. Bumped 1.8.17 to 1.8.18 (the fix
      # release). Revisit trigger: any new socket transport advisory.
      # The OSV workaround (disable long-poll and set a low
      # max_frame_size on every socket) stays available if a future
      # cone is bad.
      {:phoenix, "1.8.18"},
      # Design-system workshop (#178) — mounted at /storybook, served at
      # storybook.fluxvale.com (fleet-routed, internal-only). Exact pin,
      # same rule as every Hex dep.
      {:phoenix_storybook, "1.5.0"},
      # Blog markdown -> HTML (ADR-00025 §1): CommonMark + GFM
      # extensions, rendered once at boot into :persistent_term (no
      # client JS, no per-request markdown work). Already in the lock
      # via phoenix_storybook — direct now; the native tarball rides
      # the same rustler_precompiled staging (#230).
      {:mdex, "0.15.0"},
      {:phoenix_ecto, "4.7.0"},
      {:ecto_sql, "3.14.0"},
      {:postgrex, "0.22.4"},
      # LiveDashboard's Ecto Stats page (the query panels come from this
      # package; without it the page reports "no repository found" — the
      # repo runs, but the page filters out repos lacking a supported
      # extras package). Pinned exact like its neighbors.
      {:ecto_psql_extras, "0.8.8"},
      # Plain Oban (v1's locked version) — first consumer: the token
      # janitor, daily 03:00 UTC cron (settled on #23).
      {:oban, "2.23.0"},
      # Triggers as resource actions — #73's Instance lifecycle is the
      # first consumer; the plain-Oban janitor stays plain.
      {:ash_oban, "0.8.14"},
      {:phoenix_html, "4.4.0"},
      {:phoenix_live_reload, "1.7.0", only: :dev},
      # EEF-CVE-2026-144442 (MEDIUM, evaluated Dec 11 2026):
      # dynamic_tag/1 writes the tag name unescaped when
      # html_escape/1 returns it unchanged, and a name with a space,
      # tab, slash or equals carries attributes (onerror) into the
      # rendered tag. NOT reachable here, like the
      # ash_authentication advisory: this app never calls
      # dynamic_tag and never renders the portal component, and the
      # only caller anywhere in the tree is that portal component
      # itself, internal to phoenix_live_view, whose tag name is an
      # app-set attribute that defaults to div, so the affected
      # configuration does not exist and this bump is hygiene, not
      # remediation. Bumped 1.2.15 to 1.2.16 (the fix release).
      # Revisit trigger: any first call of dynamic_tag with an
      # untrusted tag name, or any first portal render with an
      # untrusted container. The advisory's own workaround (a fixed
      # allowlist of tag names before any untrusted call) stays
      # available if one is ever needed.
      {:phoenix_live_view, "1.2.16"},
      {:lazy_html, "0.1.14", only: :test},
      {:phoenix_live_dashboard, "0.8.7"},
      {:esbuild, "0.10.0", runtime: Mix.env() == :dev},
      {:tailwind, "0.5.1", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:swoosh, "1.28.0"},
      {:req, "0.7.4"},
      # K8s client over Req (v1 port, #69). The SA kubeconfig step stores a
      # tokenFile *path*, not the token — kubereq re-reads it, so projected
      # token rotation is handled; no client-side cache needed.
      {:kubereq, "0.4.5"},
      # YAML for catalog seed data (#70). Already in the lock as a kubereq
      # transitive — this makes the direct use explicit at the same pin.
      {:yaml_elixir, "2.12.2"},
      {:telemetry_metrics, "1.2.0"},
      {:telemetry_poller, "1.3.0"},
      # Observability (#98, ADR-0012 Am. 1): PromEx for metrics (scraped
      # at /metrics), OTEL for traces (OTLP push to in-cluster Alloy).
      # prom_ex is env-gated off in dev/test; the OTEL exporter no-ops
      # unless OTEL_EXPORTER_OTLP_ENDPOINT is set (runtime.exs).
      {:prom_ex, "1.12.0"},
      {:opentelemetry, "1.7.0"},
      # The bandit adapter instrumentation is a separate package — without
      # it, opentelemetry_phoenix's :bandit branch attaches a no-op and
      # HTTP requests produce zero server spans.
      {:opentelemetry_bandit, "0.3.0"},
      {:opentelemetry_phoenix, "2.0.1"},
      {:opentelemetry_ecto, "1.2.0"},
      {:opentelemetry_exporter, "1.11.0"},
      # Error tracking + server-side product events (ADR-0049). Exact
      # pin per the repo's pin rule.
      {:posthog, "2.20.1"},
      {:gettext, "1.0.2"},
      {:jason, "1.4.5"},
      # Decimal is already in the lock as an ash transitive; this makes
      # the direct use explicit at the same pin (the yaml_elixir
      # precedent — pricing/k8s views serialize by hand).
      {:decimal, "3.2.0"},
      {:dns_cluster, "0.2.0"},
      {:bandit, "1.14.1"}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      # local_seeds.exs stays dev/local-only (the `local` Cluster row) —
      # seeds.exs is the promotable path; see local_seeds.exs for why.
      setup: [
        "deps.get",
        "ash.setup",
        "assets.setup",
        "assets.build",
        "content.sync",
        "run priv/repo/seeds.exs",
        "run priv/repo/local_seeds.exs"
      ],
      "ecto.setup": [
        "ecto.create",
        "ecto.migrate",
        "run priv/repo/seeds.exs",
        "run priv/repo/local_seeds.exs"
      ],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      # ADR-0044 §2: the content tests (docs + blog) read the synced
      # priv copies of docs/public and docs/blog — the alias chains
      # carry the sync so a fresh checkout's suite never runs against
      # an empty content tree.
      "content.sync": ["cmd ../../scripts/sync-content.sh"],
      test: ["content.sync", "ash.setup --quiet", "test"],
      # Same DB-setup prefix as test: coveralls.json runs the suite but
      # doesn't expand the test alias on its own. --subdir makes report
      # paths repo-root-relative (apps/platform/lib/...) so they match
      # the platform flag in codecov.yml — no reliance on codecov's
      # fuzzy path-fixing, no ambiguity when a second lib/ tree lands.
      "coveralls.json": [
        "content.sync",
        "ash.setup --quiet",
        "coveralls.json --subdir apps/platform/"
      ],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": [
        "compile",
        "tailwind flux_vale",
        "tailwind storybook",
        "tailwind storybook_theme",
        "esbuild flux_vale"
      ],
      "assets.deploy": [
        "tailwind flux_vale --minify",
        "tailwind storybook --minify",
        "tailwind storybook_theme --minify",
        "esbuild flux_vale --minify",
        "phx.digest"
      ],
      precommit: ["compile --warnings-as-errors", "deps.unlock --unused", "format", "test"],
      # CI-grade gate: everything a PR must pass, in one command (#5).
      # Dialyzer joins credo: Specs enforcement (presence) + dialyzer
      # (correctness) are the two halves of the typespec story.
      # ash.codegen --check: resource↔migration drift gate — an attribute
      # edit without `mix ash.codegen` fails here, not at deploy time.
      # Tests run under ExCoveralls: same suite, plus the report CI
      # uploads to Codecov.
      ci: [
        "format --check-formatted",
        "deps.unlock --check-unused",
        "compile --warnings-as-errors",
        # Extraction hygiene: POT files must match the gettext calls in
        # the tree — the fix must run in the SAME MIX_ENV as the failing
        # gate (extraction sees test/support only under :test, where
        # cli/0 pins this alias): `MIX_ENV=test mix gettext.extract`.
        "gettext.extract --check-up-to-date",
        # ADR-00025 §1: invalid post frontmatter fails the build loudly
        # (the task lints the repo-root docs/blog source tree since
        # ADR-0044 moved the content home; the loader re-checks the
        # synced priv copy at boot)
        "blog.lint",
        # ADR-0044 §4: invalid public docs content fails the build
        # loudly, same lane (the task lints the repo-root docs/public)
        "docs.lint",
        # ADR-0044 Am. 3: invalid comparison-page content fails the
        # build loudly, same lane (the task lints repo-root docs/compare)
        "compare.lint",
        "ash.codegen --check",
        "credo --strict",
        "dialyzer",
        "coveralls.json"
      ]
    ]
  end
end
