defmodule FluxVale.Infrastructure.Instance.RestartTest do
  @moduledoc """
  The `:restart` action (#998): the member restart verb. The guard
  admits only `:running` and every other state refuses with copy
  naming its right verb, the roll forks on the live `app-env` Secret
  (found, the env seam rolls with the delivery stamp, absent, an
  env-bearing row refuses as drifted while an env-less row rolls bare
  only when the live Deployment no longer consumes the Secret), a
  failed roll rolls `restarted_at` back, the optimistic lock refuses a
  racing second restart, the publish lands on `instances:<id>`, and
  the PaperTrail version is the audit record.
  """

  use FluxVale.DataCase, async: false
  use Mimic

  import ExUnit.CaptureLog

  alias FluxVale.Clients.K8s
  alias FluxVale.Clients.K8s.Resources.Deployment
  alias FluxVale.Clients.K8s.Resources.Secret
  alias FluxVale.Infrastructure.Instance
  alias FluxVale.Infrastructure.Operations.InstanceEnvSecret
  alias FluxVale.Infrastructure.Operations.RestartInstance
  alias FluxVale.TestSupport.AccountsFixtures
  alias FluxVale.TestSupport.BillingFixtures
  alias FluxVale.TestSupport.InstanceFixtures

  require Ash.Query

  setup :verify_on_exit!

  setup do
    InstanceFixtures.local_cluster!()
    {org, user} = BillingFixtures.grant_free_org!()
    BillingFixtures.funded_wallet!(org: org)
    stub(K8s, :kubeconfig, fn _ref -> {:ok, %{}} end)
    stub(Kubereq, :attach, fn req, _opts -> req end)

    %{user: user}
  end

  # A legal path from :pending to each status (StatusTransition's map),
  # so every test stages its row through the funnel.
  @paths %{
    pending: [],
    deploying: [:deploying],
    starting: [:deploying, :starting],
    no_capacity: [:deploying, :starting, :no_capacity],
    running: [:deploying, :starting, :running],
    sleeping: [:deploying, :starting, :running, :sleeping],
    restoring: [:deploying, :starting, :running, :restoring],
    stopped: [:deploying, :starting, :running, :stopped],
    error: [:error],
    deleting: [:deleting],
    lost: [:deploying, :starting, :lost]
  }

  defp create!(user, opts) do
    version = Keyword.get_lazy(opts, :version, fn -> InstanceFixtures.app_version!() end)

    base = %{name: "Restart #{System.unique_integer([:positive])}", app_version_id: version.id}
    attrs = if env = Keyword.get(opts, :env), do: Map.put(base, :env_vars, env), else: base

    created = Instance.create!(attrs, actor: user)

    instance = walk!(created, Map.get(@paths, Keyword.get(opts, :status, :pending)))

    if Keyword.get(opts, :pin, false) do
      InstanceFixtures.pin!(instance, namespace: "ns-live")
    else
      instance
    end
  end

  defp walk!(row, []), do: row

  defp walk!(row, [status | rest]) do
    row
    |> Ash.Changeset.for_update(:update_status, %{status: status}, authorize?: false)
    |> Ash.update!()
    |> walk!(rest)
  end

  defp restart(instance, user) do
    instance
    |> Ash.Changeset.for_update(:restart, %{}, actor: user)
    |> Ash.update()
  end

  defp restart!(instance, user) do
    assert {:ok, updated} = restart(instance, user)
    updated
  end

  defp reload!(instance), do: Instance.get_by_id!(instance.id, authorize?: false)

  defp versions!(instance_id) do
    Instance.Version
    |> Ash.Query.filter(version_source_id == ^instance_id)
    |> Ash.Query.sort(version_inserted_at: :asc)
    |> Ash.read!(authorize?: false)
  end

  defp stub_secret(data) do
    stub(Secret, :get_data, fn _kc, _ns, "app-env" -> {:ok, data} end)
  end

  defp stub_secret_missing do
    stub(Secret, :get_data, fn _kc, _ns, "app-env" ->
      {:error, %K8s.Error{status_code: 404, reason: :not_found, message: "absent"}}
    end)
  end

  # A live Deployment manifest shaped as `Deployment.env_from?` reads
  # it: the APP container's envFrom names `app-env` when `consumes?`,
  # an empty list when not.
  defp deployment_manifest(consumes?) do
    env_from =
      if consumes? do
        [%{"secretRef" => %{"name" => "app-env"}}]
      else
        []
      end

    %{
      "spec" => %{
        "template" => %{
          "spec" => %{
            "containers" => [%{"name" => "app", "envFrom" => env_from}]
          }
        }
      }
    }
  end

  defp stub_deployment_get(manifest) do
    stub(Deployment, :get, fn _kc, "ns-live", "app" -> {:ok, manifest} end)
  end

  defp expect_roll(opts_collector \\ fn _opts -> :ok end) do
    expect(Deployment, :restart, fn _kc, "ns-live", "app", opts ->
      opts_collector.(opts)
      {:ok, %{}}
    end)
  end

  # The audit line is :info and the test config's level is :warning.
  # Capture-and-restore (the repo's global-state convention).
  defp capture_info_log(fun) do
    previous_level = Logger.level()
    Logger.configure(level: :info)

    try do
      capture_log(fun)
    after
      Logger.configure(level: previous_level)
    end
  end

  defp assert_error(result, message) do
    assert {:error, error} = result
    assert Exception.message(error) =~ message
  end

  describe "the happy path" do
    test "a running instance restarts and stamps restarted_at without touching status or anchors",
         %{user: user} do
      instance = create!(user, status: :running, pin: true)
      before = reload!(instance)
      stub_secret(%{"KEEP" => "1"})
      expect_roll()

      assert {:ok, updated} = restart(instance, user)

      assert updated.status == :running
      assert DateTime.diff(updated.restarted_at, DateTime.utc_now()) in [-1, 0, 1]

      after_row = reload!(instance)
      assert after_row.restarted_at
      assert after_row.status == :running
      assert after_row.running_since == before.running_since
      assert after_row.storage_metering_since == before.storage_metering_since
      assert after_row.unbilled_running_usec == before.unbilled_running_usec
    end

    test "the found-Secret arm rolls through the env seam with the delivery stamp", %{user: user} do
      instance = create!(user, status: :running, pin: true)
      stub_secret(%{"KEEP" => "1", "LIVE_ONLY" => "live"})

      expect_roll(fn opts -> send(self(), {:roll, opts}) end)

      restart!(instance, user)

      assert_received {:roll, opts}
      assert opts[:ensure_env_from] == "app-env"

      assert opts[:env_state] ==
               InstanceEnvSecret.env_state_hash(%{"KEEP" => "1", "LIVE_ONLY" => "live"})
    end
  end

  describe "the env-less branch" do
    test "an absent Secret rolls bare with no options", %{user: user} do
      instance = create!(user, status: :running, pin: true)
      stub_secret_missing()

      # The row reads env-less, the live Deployment still decides: no
      # envFrom reference left, the bare roll is safe.
      stub_deployment_get(deployment_manifest(false))

      expect_roll(fn opts -> send(self(), {:bare_roll, opts}) end)

      assert {:ok, updated} = restart(instance, user)
      assert updated.restarted_at

      # The bare roll carries NOTHING: no envFrom ensure (an envFrom
      # pointing at the missing Secret is a CreateContainerConfigError)
      # and no env-state stamp (no delivered env to name).
      assert_received {:bare_roll, []}
    end
  end

  describe "the drifted Secret refusal" do
    # The two row-side refusals carry no Deployment stub at all: a
    # live-Deployment read (or a roll) would crash on it, proving the
    # row check fires FIRST. The env-less drift test below stubs only
    # the GET, no restart: a bare roll would crash the same way.
    test "an env-bearing row with a missing Secret refuses before any roll", %{user: user} do
      instance = create!(user, status: :running, pin: true, env: %{"KEEP" => "1"})
      stub_secret_missing()

      assert_error(restart(instance, user), "the instance's live env Secret is missing")
      assert reload!(instance).restarted_at == nil
    end

    test "a backing-services row with a missing Secret refuses too", %{user: user} do
      version = InstanceFixtures.backing_version!()
      instance = create!(user, version: version, status: :running, pin: true)
      stub_secret_missing()

      # The row's env is empty here: the refusal rides the backing
      # services arm (the deploy seeds the Secret from the backing URLs
      # alone), the other half of the expectation predicate.
      reloaded = reload!(instance)
      assert reloaded.env_vars == %{}
      assert reloaded.backing_services != []
      assert_error(restart(instance, user), "redeploy to repair")
      assert reload!(instance).restarted_at == nil
    end

    # The fourth fork: the row reads env-less but the workload still
    # consumes the missing Secret (drift can strip the row's env
    # without removing the envFrom reference, or delete the Secret
    # after). Same drift, same refusal, never a bare roll.
    test "an env-less row whose live Deployment still consumes the Secret refuses", %{
      user: user
    } do
      instance = create!(user, status: :running, pin: true)
      stub_secret_missing()
      stub_deployment_get(deployment_manifest(true))

      assert_error(restart(instance, user), "the instance's live env Secret is missing")
      assert reload!(instance).restarted_at == nil
    end
  end

  describe "every non-running state refuses" do
    @refusals %{
      pending: "deploy it first",
      deploying: "retry when it settles",
      starting: "retry when it settles",
      no_capacity: "retry when it settles",
      sleeping: "wake it first",
      restoring: "retry when it settles",
      stopped: "start it first",
      error: "deploy it first",
      deleting: "being torn down",
      lost: "deploy it first"
    }

    for {status, hint} <- @refusals do
      test "#{status}", %{user: user} do
        status = unquote(status)
        hint = unquote(hint)
        instance = create!(user, status: status)

        assert {:error, error} = restart(instance, user)
        message = Exception.message(error)
        assert message =~ "cannot restart instance in #{status} state"
        assert message =~ hint

        refute reload!(instance).restarted_at
      end
    end
  end

  describe "the cluster failure arms" do
    test "a failed env-seam roll rolls restarted_at back", %{user: user} do
      instance = create!(user, status: :running, pin: true)
      stub_secret(%{"KEEP" => "1"})

      stub(Deployment, :restart, fn _kc, _ns, _n, _opts ->
        {:error, %K8s.Error{status_code: 500, reason: :unknown, message: "roll refused"}}
      end)

      assert_error(restart(instance, user), "the app could not be restarted")
      assert reload!(instance).restarted_at == nil

      # The version row is the audit record: a rolled-back write leaves none.
      all_versions = versions!(instance.id)
      refute Enum.any?(all_versions, &(&1.version_action_name == :restart))
    end

    test "a failed bare roll rolls restarted_at back", %{user: user} do
      instance = create!(user, status: :running, pin: true)
      stub_secret_missing()

      # The row reads env-less, the live Deployment still decides
      # before the roll: the GET failing here is what the test pins.
      stub_deployment_get(deployment_manifest(false))

      stub(Deployment, :restart, fn _kc, _ns, _n, _opts ->
        {:error, %K8s.Error{status_code: 429, reason: :unavailable, message: "roll refused"}}
      end)

      assert_error(restart(instance, user), "the app could not be restarted")
      assert reload!(instance).restarted_at == nil
    end

    test "an unreachable cluster refuses honestly before any roll", %{user: user} do
      instance = create!(user, status: :running, pin: true)

      stub(K8s, :kubeconfig, fn _ref ->
        {:error, %K8s.Error{status_code: 503, reason: :unavailable, message: "down"}}
      end)

      assert_error(restart(instance, user), "the cluster is unreachable, nothing was changed")
      assert reload!(instance).restarted_at == nil
    end

    test "a failed live-Secret read refuses instead of guessing the roll's shape", %{user: user} do
      instance = create!(user, status: :running, pin: true)

      stub(Secret, :get_data, fn _kc, _ns, "app-env" ->
        {:error, %K8s.Error{status_code: 500, reason: :unknown, message: "read failed"}}
      end)

      assert_error(restart(instance, user), "the app could not be restarted")
      assert reload!(instance).restarted_at == nil
    end

    test "a failed live-Deployment read on an env-less row refuses instead of guessing",
         %{user: user} do
      instance = create!(user, status: :running, pin: true)
      stub_secret_missing()

      stub(Deployment, :get, fn _kc, _ns, "app" ->
        {:error, %K8s.Error{status_code: 500, reason: :unknown, message: "read failed"}}
      end)

      assert_error(restart(instance, user), "the app could not be restarted")
      assert reload!(instance).restarted_at == nil
    end

    test "a running row without a live namespace refuses honestly", %{user: user} do
      instance = create!(user, status: :running)

      assert_error(restart(instance, user), "no live namespace")
      assert reload!(instance).restarted_at == nil
    end
  end

  describe "concurrency" do
    test "a racing second restart refuses on the optimistic lock", %{user: user} do
      instance = create!(user, status: :running, pin: true)
      stub_secret_missing()
      stub_deployment_get(deployment_manifest(false))
      expect_roll()

      assert {:ok, _first} = restart(instance, user)

      # The same struct is now stale: the first restart bumped the
      # row's version underneath it.
      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               restart(instance, user)
    end
  end

  describe "events" do
    test "a restart publishes the record on instances:<id>", %{user: user} do
      instance = create!(user, status: :running, pin: true)
      stub_secret_missing()
      stub_deployment_get(deployment_manifest(false))
      expect_roll()

      Phoenix.PubSub.subscribe(FluxVale.PubSub, "instances:#{instance.id}")

      assert {:ok, updated} = restart(instance, user)

      assert_received %Ash.Notifier.Notification{action: %{name: :restart}, data: notified}
      assert notified.id == updated.id
      assert notified.restarted_at
    end
  end

  describe "the audit trail" do
    test "the PaperTrail version records the action name and the actor", %{user: user} do
      instance = create!(user, status: :running, pin: true)
      stub_secret_missing()
      stub_deployment_get(deployment_manifest(false))
      expect_roll()

      restart!(instance, user)

      all_versions = versions!(instance.id)
      restart_versions = Enum.filter(all_versions, &(&1.version_action_name == :restart))

      assert [restart_version] = restart_versions
      assert restart_version.user_id == user.id
      refute is_nil(restart_version.changes["restarted_at"])
    end

    test "the info log line names the instance and the actor", %{user: user} do
      instance = create!(user, status: :running, pin: true)
      stub_secret_missing()
      stub_deployment_get(deployment_manifest(false))
      expect_roll()

      log =
        capture_info_log(fn ->
          restart!(instance, user)
        end)

      assert log =~ "instance restarted instance=#{instance.id}"
      assert log =~ "actor=#{user.id}"
    end

    test "an actorless call logs the honest nil actor", %{user: user} do
      instance = create!(user, status: :running, pin: true)
      stub_secret_missing()
      stub_deployment_get(deployment_manifest(false))
      stub(Deployment, :restart, fn _kc, _ns, _n, _opts -> {:ok, %{}} end)

      # The system-caller posture: the operation called DIRECTLY at
      # arity 1, no opts and no actor (the operations-test family
      # calls operations directly), and the domain delegate over it.
      # The direct /1 call is what executes the default-arg head.
      log =
        capture_info_log(fn ->
          assert :ok = RestartInstance.call(instance)
          assert :ok = FluxVale.Infrastructure.restart_instance(instance)
        end)

      # The nil actor renders as the empty string after `actor=`
      # (Elixir interpolates nil as an empty string, verified in the
      # round-3 delta exchange), pinned through the line's newline, so
      # no value can hide after it.
      assert log =~ "instance restarted instance=#{instance.id} actor=\n"
    end
  end

  describe "policy" do
    test "a non-member is Forbidden", %{user: user} do
      instance = create!(user, status: :running, pin: true)
      {_other_org, stranger} = BillingFixtures.grant_free_org!()

      assert {:error, %Ash.Error.Forbidden{}} = restart(instance, stranger)
      assert reload!(instance).restarted_at == nil
    end

    test "a platform admin bypasses membership", %{user: user} do
      instance = create!(user, status: :running, pin: true)
      admin = AccountsFixtures.platform_admin!()
      stub_secret_missing()
      stub_deployment_get(deployment_manifest(false))
      expect_roll()

      assert {:ok, updated} = restart(instance, admin)
      assert updated.restarted_at
    end
  end
end
