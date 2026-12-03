defmodule FluxVale.RuntimeConfigTest do
  @moduledoc """
  The env-scoped gates in `config/runtime.exs` that keep a stray shell
  export from changing a suite/dev run's shape (#172): the
  `INSTANCES_SLUG_PREFIX` block and the `POSTMARK_API_KEY` mailer gate
  are both inert in the envs whose config files pin the answer
  (test.exs pins the Test adapter; config.exs pins Local for dev).

  The file is read through `Config.Reader` — the same evaluation the
  release uses — so the assertions are about the real file, not a
  paraphrase of it. Not async: env vars are VM-global.
  """

  use ExUnit.Case, async: false

  alias FluxVale.Janitor.ReconcileAccessAdmission

  @runtime_config Path.expand("../../config/runtime.exs", __DIR__)

  # Prod's block insists on these; set so the prod reads below don't
  # raise. PLATFORM_ENV rides along (#196): a prod-shaped run without
  # it is exactly the misconfiguration the block refuses to boot on.
  # The Turnstile pair rides along too (#967): the same raise shape.
  @prod_env %{
    "DATABASE_URL" => "ecto://u:p@h/db",
    "SECRET_KEY_BASE" => "test-secret-key-base",
    "TOKEN_SIGNING_SECRET" => "test-token-signing-secret",
    "PLATFORM_ENV" => "production",
    "ACCESS_GATEWAY_NAMESPACE" => "fluxvale-access",
    "TURNSTILE_SITE_KEY" => "1x00000000000000000000AA",
    "TURNSTILE_SECRET_KEY" => "1x0000000000000000000000000000000AA"
  }

  describe "INSTANCES_SLUG_PREFIX" do
    test "is inert in test — a stray export never prefixes minted slugs" do
      with_env(%{"INSTANCES_SLUG_PREFIX" => "stg"}, fn ->
        refute Keyword.has_key?(read!(:test)[:flux_vale] || [], :instances_slug_prefix)
      end)
    end

    test "is not validated in test — a bad value can't fail the suite at boot" do
      with_env(%{"INSTANCES_SLUG_PREFIX" => "Not A Prefix"}, fn ->
        assert read!(:test)
      end)
    end

    test "still applies (and validates) outside test" do
      with_env(%{"INSTANCES_SLUG_PREFIX" => "stg"}, fn ->
        assert read!(:dev)[:flux_vale][:instances_slug_prefix] == "stg"
      end)

      with_env(%{"INSTANCES_SLUG_PREFIX" => "Not A Prefix"}, fn ->
        assert_raise ArgumentError, ~r/INSTANCES_SLUG_PREFIX/, fn -> read!(:dev) end
      end)
    end
  end

  describe "ACCESS_DOMAIN_MONTHLY_CENTS (ADR-0040 Amendment 2)" do
    test "is ignored everywhere: custom domains are free and no rate key exists" do
      with_env(%{"ACCESS_DOMAIN_MONTHLY_CENTS" => "500"}, fn ->
        # The env override is gone with the accrual. A stale deploy
        # variable must not be able to resurrect a domain price.
        refute Keyword.has_key?(read!(:dev)[:flux_vale] || [], :access_domain_pricing)
        refute Keyword.has_key?(read!(:test)[:flux_vale] || [], :access_domain_pricing)
      end)
    end
  end

  describe "IDLE_SWEEP_CRONEXPR (#210 part 3)" do
    test "is inert in test — a stray export never compresses the suite's cadence" do
      with_env(%{"IDLE_SWEEP_CRONEXPR" => "* * * * *"}, fn ->
        oban = read!(:test)[:flux_vale][Oban] || []
        refute Keyword.has_key?(oban, :plugins)
      end)
    end

    test "reslots only the idle-sweep entry outside test" do
      with_env(%{"IDLE_SWEEP_CRONEXPR" => "* * * * *"}, fn ->
        oban = read!(:dev)[:flux_vale][Oban]
        plugins = Keyword.get(oban, :plugins, [])
        {_plugin, cron_opts} = List.keyfind(plugins, Oban.Plugins.Cron, 0)
        crontab = Keyword.get(cron_opts, :crontab, [])

        assert {"* * * * *", FluxVale.Workers.IdleInstanceSweep} in crontab
        # The other entries keep their config.exs homes — the override
        # reslots one line, it doesn't fork the crontab.
        assert {"0 3 * * *", FluxVale.Janitor.PruneExpiredTokens} in crontab
        assert {"7 * * * *", FluxVale.Workers.ZeroBalanceSweep} in crontab
        assert {"13 * * * *", FluxVale.Workers.StrandedInstanceSweep} in crontab
        # #364's stale top-up sweep.
        assert {"17 * * * *", FluxVale.Workers.StaleTopupSweep} in crontab
        assert {"6-59/5 * * * *", FluxVale.Workers.BackupSweep} in crontab
        assert {"1-59/15 * * * *", FluxVale.Janitor.VerifyAccessDomains} in crontab
        # ADR-0040 Am. 6's address refresher, every minute.
        assert {"* * * * *", FluxVale.Janitor.ReconcileAccessAdmission} in crontab
        # The same pass, every 15 minutes, UNCONDITIONAL.
        assert {"7-59/15 * * * *", FluxVale.Janitor.ReconcileAccessAdmission,
                args: %{"force" => true}} in crontab

        # #829's auto-recharge reminder sweep.
        assert {"23 * * * *", FluxVale.Workers.RechargeSweep} in crontab
        # ADR-0040 Amendment 2: no domain-accrual tick exists.
        refute Enum.any?(crontab, fn entry -> inspect(entry) =~ "AccessDomainSettle" end)

        # #360 slice 3's request-window prune (daily, off the token prune).
        assert {"15 3 * * *", FluxVale.Janitor.PruneRequestWindows} in crontab
        # #360 slice 5's audit-event sweep (daily, off the 03:15 windows).
        assert {"30 3 * * *", FluxVale.Janitor.PruneAuditEvents} in crontab
        # #362's device-code sweep (daily, off the 03:30 audit sweep).
        assert {"45 3 * * *", FluxVale.Janitor.PruneDeviceCodes} in crontab
        # #766's OAuth sweeps (daily, off the 03:45 device codes).
        assert {"0 4 * * *", FluxVale.Janitor.PruneOAuthCodes} in crontab
        assert {"15 4 * * *", FluxVale.Janitor.PruneOAuthAuditEvents} in crontab
        # #886's device-grant sweep (daily, off the 04:15 OAuth audit).
        assert {"30 4 * * *", FluxVale.Janitor.PruneDeviceGrants} in crontab
        assert length(crontab) == 16
      end)
    end

    test "raises on a malformed expression — name the env var, not Oban's parser" do
      with_env(%{"IDLE_SWEEP_CRONEXPR" => "not a cron"}, fn ->
        assert_raise ArgumentError, ~r/IDLE_SWEEP_CRONEXPR/, fn -> read!(:dev) end
      end)
    end
  end

  describe "RECHARGE_SWEEP_CRONEXPR (#829 L2)" do
    test "is inert in test — a stray export never compresses the suite's cadence" do
      with_env(%{"RECHARGE_SWEEP_CRONEXPR" => "* * * * *"}, fn ->
        oban = read!(:test)[:flux_vale][Oban] || []
        refute Keyword.has_key?(oban, :plugins)
      end)
    end

    test "reslots only the recharge-sweep entry outside test" do
      with_env(%{"RECHARGE_SWEEP_CRONEXPR" => "*/2 * * * *"}, fn ->
        oban = read!(:dev)[:flux_vale][Oban]
        plugins = Keyword.get(oban, :plugins, [])
        {_plugin, cron_opts} = List.keyfind(plugins, Oban.Plugins.Cron, 0)
        crontab = Keyword.get(cron_opts, :crontab, [])

        assert {"*/2 * * * *", FluxVale.Workers.RechargeSweep} in crontab
        # The neighbours keep their config.exs homes — the override
        # reslots one line, it doesn't fork the crontab.
        assert {"7 * * * *", FluxVale.Workers.ZeroBalanceSweep} in crontab
        assert {"13 * * * *", FluxVale.Workers.StrandedInstanceSweep} in crontab
        assert {"17 * * * *", FluxVale.Workers.StaleTopupSweep} in crontab
        assert length(crontab) == 16
      end)
    end

    test "raises on a malformed expression — name the env var, not Oban's parser" do
      with_env(%{"RECHARGE_SWEEP_CRONEXPR" => "not a cron"}, fn ->
        assert_raise ArgumentError, ~r/RECHARGE_SWEEP_CRONEXPR/, fn -> read!(:dev) end
      end)
    end
  end

  # ADR-0040 Am. 6: the minute pass's queue is declared where the job
  # reads it (config.exs's Oban config — queues never ride runtime.exs),
  # and the worker declares the same queue, so a rename can never leave
  # the cron job on an undeclared queue.
  describe "the admission pass's queue (ADR-0040 Am. 6)" do
    test "the minute pass is on the crontab and its queue is declared for it" do
      oban = Application.fetch_env!(:flux_vale, Oban)
      plugins = Keyword.get(oban, :plugins, [])
      {_plugin, cron_opts} = List.keyfind(plugins, Oban.Plugins.Cron, 0)

      assert {"* * * * *", FluxVale.Janitor.ReconcileAccessAdmission} in Keyword.get(
               cron_opts,
               :crontab,
               []
             )

      assert {:access_admission, 1} in Keyword.get(oban, :queues, [])

      assert ReconcileAccessAdmission.__opts__()[:queue] == :access_admission
    end
  end

  describe "PLATFORM_ENV (#196)" do
    test "is required in :prod — unset refuses to boot rather than share one label" do
      with_env(Map.delete(@prod_env, "PLATFORM_ENV"), fn ->
        assert_raise ArgumentError, ~r/PLATFORM_ENV is required/, fn -> read!(:prod) end
      end)
    end

    test "a bad value raises in any env; unset leaves the config.exs default alone in dev" do
      # Unset first — with_env restores at test end, not between blocks,
      # so a lingering bad value would poison the unset read.
      with_env(%{}, fn ->
        refute Keyword.has_key?(read!(:dev)[:flux_vale] || [], :platform_env)
      end)

      with_env(%{"PLATFORM_ENV" => "not a label!"}, fn ->
        assert_raise ArgumentError, ~r/not a valid k8s label value/, fn -> read!(:dev) end
      end)

      # \z, not $: PCRE's $ matches before a trailing newline, and a
      # "staging\n" off a mounted Secret must fail at boot — not at the
      # k8s label rejection on the first deploy.
      with_env(%{"PLATFORM_ENV" => "staging\n"}, fn ->
        assert_raise ArgumentError, ~r/not a valid k8s label value/, fn -> read!(:dev) end
      end)
    end
  end

  describe "POSTMARK_API_KEY" do
    test "is inert in dev — a stray export keeps dev on the Local adapter" do
      with_env(%{"POSTMARK_API_KEY" => "stray-key"}, fn ->
        refute Keyword.has_key?(read!(:dev)[:flux_vale], FluxVale.Mailer)
      end)
    end

    test "is inert in test — the suite stays on Swoosh.Adapters.Test" do
      with_env(%{"POSTMARK_API_KEY" => "stray-key"}, fn ->
        refute Keyword.has_key?(read!(:test)[:flux_vale], FluxVale.Mailer)
      end)
    end

    test "flips delivery to Postmark in prod-shaped runs" do
      with_env(Map.put(@prod_env, "POSTMARK_API_KEY", "prod-key"), fn ->
        assert read!(:prod)[:flux_vale][FluxVale.Mailer] == [
                 adapter: Swoosh.Adapters.Postmark,
                 api_key: "prod-key"
               ]
      end)
    end
  end

  defp read!(env), do: Config.Reader.read!(@runtime_config, env: env)

  describe "ACCESS_DOMAINS_ISSUER (ADR-0040 S1)" do
    test "is inert in test — a stray export never re-points the registry's issuer" do
      with_env(%{"ACCESS_DOMAINS_ISSUER" => "evil-issuer"}, fn ->
        # Pin the READ result, not the app env: Config.Reader never
        # touches the app env, so only the read proves the guard held
        # (CodeRabbit #494: an app-env assertion cannot fail on the
        # regression this test exists to catch).
        # nil = the runtime layer contributes NO issuer in test (the
        # dev-safe base lives in config.exs, which Config.Reader here
        # does not read); the override must not appear either.
        assert is_nil(read!(:test)[:flux_vale][:access_domains][:issuer])
      end)
    end

    test "overrides the issuer in a prod-shaped run" do
      with_env(Map.put(@prod_env, "ACCESS_DOMAINS_ISSUER", "letsencrypt-prod"), fn ->
        assert read!(:prod)[:flux_vale][:access_domains][:issuer] == "letsencrypt-prod"
      end)
    end
  end

  describe "MCP_RESOURCE_URLS (#766)" do
    test "an empty override is unset, so the staging default survives" do
      env =
        Map.merge(@prod_env, %{
          "PHX_HOST" => "staging.fluxvale.com",
          "MCP_RESOURCE_URLS" => "",
          "MCP_SERVER_URL" => nil
        })

      with_env(env, fn ->
        assert read!(:prod)[:flux_vale][:mcp_oauth][:resource_urls] == [
                 "https://mcp-staging.fluxvale.com/mcp"
               ]
      end)
    end

    test "a non-empty override is split and trimmed" do
      with_env(
        Map.put(
          @prod_env,
          "MCP_RESOURCE_URLS",
          " https://mcp.example/mcp , https://alt.example/mcp "
        ),
        fn ->
          assert read!(:prod)[:flux_vale][:mcp_oauth][:resource_urls] == [
                   "https://mcp.example/mcp",
                   "https://alt.example/mcp"
                 ]
        end
      )
    end
  end

  describe "MCP_SERVER_URL in the allowlist (#795)" do
    test "the configured endpoint leads the host default" do
      env =
        Map.merge(@prod_env, %{
          "PHX_HOST" => "staging.fluxvale.com",
          "MCP_SERVER_URL" => "https://mcp.example/mcp",
          "MCP_RESOURCE_URLS" => nil
        })

      with_env(env, fn ->
        assert read!(:prod)[:flux_vale][:mcp_oauth][:resource_urls] == [
                 "https://mcp.example/mcp",
                 "https://mcp-staging.fluxvale.com/mcp"
               ]
      end)
    end

    test "an endpoint equal to the host default appears once" do
      env =
        Map.merge(@prod_env, %{
          "PHX_HOST" => "staging.fluxvale.com",
          "MCP_SERVER_URL" => "https://mcp-staging.fluxvale.com/mcp",
          "MCP_RESOURCE_URLS" => nil
        })

      with_env(env, fn ->
        assert read!(:prod)[:flux_vale][:mcp_oauth][:resource_urls] == [
                 "https://mcp-staging.fluxvale.com/mcp"
               ]
      end)
    end

    test "an explicit MCP_RESOURCE_URLS wins whole — no union" do
      env =
        Map.merge(@prod_env, %{
          "PHX_HOST" => "staging.fluxvale.com",
          "MCP_SERVER_URL" => "https://mcp.example/mcp",
          "MCP_RESOURCE_URLS" => "https://explicit.example/mcp"
        })

      with_env(env, fn ->
        assert read!(:prod)[:flux_vale][:mcp_oauth][:resource_urls] == [
                 "https://explicit.example/mcp"
               ]
      end)
    end
  end

  describe "MCP handoff (#765)" do
    test "is inert in test — a stray MCP_* export never flips the fixtures" do
      with_env(
        %{"MCP_AUTH_MODE" => "oauth", "MCP_SERVER_URL" => "https://evil.example/mcp"},
        fn ->
          read = read!(:test)[:flux_vale]
          refute Keyword.has_key?(read || [], :mcp_auth_mode)
          refute Keyword.has_key?(read || [], :mcp_server_url)
        end
      )
    end

    test "picks the staging MCP host from PLATFORM_ENV" do
      with_env(Map.put(@prod_env, "PLATFORM_ENV", "staging"), fn ->
        assert read!(:prod)[:flux_vale][:mcp_server_url] ==
                 "https://mcp-staging.fluxvale.com/mcp"
      end)
    end

    test "the explicit URL wins, trailing slash trimmed, and must be https" do
      with_env(Map.put(@prod_env, "MCP_SERVER_URL", "https://mcp.example/mcp/"), fn ->
        assert read!(:prod)[:flux_vale][:mcp_server_url] == "https://mcp.example/mcp"
      end)

      with_env(Map.put(@prod_env, "MCP_SERVER_URL", "http://mcp.example/mcp"), fn ->
        assert_raise ArgumentError, ~r/MCP_SERVER_URL must be an https/, fn ->
          read!(:prod)
        end
      end)
    end

    test "the auth mode switch refuses an unknown value" do
      with_env(Map.put(@prod_env, "MCP_AUTH_MODE", "saml"), fn ->
        assert_raise ArgumentError, ~r/MCP_AUTH_MODE=.* is not pat/, fn ->
          read!(:prod)
        end
      end)
    end
  end

  describe "ACCESS_GATEWAY_NAMESPACE (#273 D2)" do
    @ns "fluxvale-access-prod"

    test "overrides the access namespace in a prod-shaped run — the one value every access-edge write resolves" do
      with_env(Map.put(@prod_env, "ACCESS_GATEWAY_NAMESPACE", @ns), fn ->
        assert read!(:prod)[:flux_vale][:access_gateway][:namespace] == @ns
      end)
    end

    test "is inert in test — a stray export never re-points the suite's namespace" do
      with_env(%{"ACCESS_GATEWAY_NAMESPACE" => "evil-ns"}, fn ->
        # Pin the READ result: Config.Reader never touches the app env,
        # so only the read proves the guard held (the #172 stance).
        assert is_nil(read!(:test)[:flux_vale][:access_gateway])
      end)
    end

    test "unset outside prod-mode contributes no key — config.exs's local default stands" do
      # nil in the map CLEARS an ambient export (with_env restores at
      # test end, not between blocks).
      with_env(%{"ACCESS_GATEWAY_NAMESPACE" => nil}, fn ->
        refute Keyword.has_key?(read!(:dev)[:flux_vale] || [], :access_gateway)
      end)
    end

    test "a prod-mode boot without it raises naming it (unset and empty alike)" do
      for unset <- [nil, ""] do
        with_env(Map.put(@prod_env, "ACCESS_GATEWAY_NAMESPACE", unset), fn ->
          assert_raise ArgumentError, ~r/ACCESS_GATEWAY_NAMESPACE is required/, fn ->
            read!(:prod)
          end
        end)
      end
    end

    test "a value that is not a DNS-1123 label raises naming it; both deployed names pass" do
      with_env(Map.put(@prod_env, "ACCESS_GATEWAY_NAMESPACE", "FluxVale_Access"), fn ->
        assert_raise ArgumentError, ~r/ACCESS_GATEWAY_NAMESPACE=.* is not a DNS-1123 label/, fn ->
          read!(:prod)
        end
      end)

      # The exact values the fleet overlays carry today.
      for deployed <- ["fluxvale-access", "fluxvale-access-prod"] do
        with_env(Map.put(@prod_env, "ACCESS_GATEWAY_NAMESPACE", deployed), fn ->
          assert read!(:prod)[:flux_vale][:access_gateway][:namespace] == deployed
        end)
      end
    end
  end

  defp with_env(vars, fun) do
    originals = Map.new(vars, fn {name, _value} -> {name, System.get_env(name)} end)

    on_exit(fn -> Enum.each(originals, &restore_env/1) end)

    Enum.each(vars, fn
      {name, nil} -> System.delete_env(name)
      {name, value} -> System.put_env(name, value)
    end)

    fun.()
  end

  defp restore_env({name, nil}), do: System.delete_env(name)
  defp restore_env({name, value}), do: System.put_env(name, value)
end
