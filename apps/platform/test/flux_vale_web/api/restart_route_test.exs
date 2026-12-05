defmodule FluxValeWeb.Api.RestartRouteTest do
  @moduledoc false

  # #998: PATCH /api/v1/instances/:id/restart, the roll verb's wire
  # contract. Member-gated (instances:write), the standard detail
  # document back (the row stays running and restarted_at is
  # non-public, so the marker never rides the wire), honest 400s from
  # the state guard and the cluster arms, and the house refusals (a
  # foreign row reads 404, a read-only token 403 at the scope gate).

  use FluxValeWeb.ConnCase, async: false
  use Mimic

  setup :verify_on_exit!

  alias FluxVale.Clients.K8s
  alias FluxVale.Clients.K8s.Resources.Deployment
  alias FluxVale.Clients.K8s.Resources.Secret
  alias FluxVale.Infrastructure.Instance
  alias FluxVale.TestSupport.ApiPat
  alias FluxVale.TestSupport.BillingFixtures
  alias FluxVale.TestSupport.InstanceFixtures

  # The guard's refusal copy, the resource's own map: every
  # non-running state names itself and the right verb.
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

  defp auth(conn, pat), do: put_req_header(conn, "authorization", "Bearer " <> pat)

  defp patch_restart(conn, pat, instance) do
    conn
    |> auth(pat)
    |> put_req_header("content-type", "application/vnd.api+json")
    |> patch("/api/v1/instances/#{instance.id}/restart", %{
      "data" => %{"type" => "instance", "id" => instance.id, "attributes" => %{}}
    })
  end

  defp member_instance!(opts) do
    InstanceFixtures.local_cluster!()
    user = elem(ApiPat.member!(), 0)
    BillingFixtures.mark_user_paid!(user)
    version = Keyword.get_lazy(opts, :version, fn -> InstanceFixtures.app_version!() end)

    base = %{name: "Restart #{System.unique_integer([:positive])}", app_version_id: version.id}
    attrs = if env = Keyword.get(opts, :env), do: Map.put(base, :env_vars, env), else: base
    created = Instance.create!(attrs, actor: user)

    walked =
      Enum.reduce(@paths[Keyword.get(opts, :status, :pending)], created, fn status, current ->
        current
        |> Ash.Changeset.for_update(:update_status, %{status: status}, authorize?: false)
        |> Ash.update!()
      end)

    instance =
      if Keyword.get(opts, :pin, false) do
        InstanceFixtures.pin!(walked, namespace: "ns-live")
      else
        walked
      end

    {user, instance}
  end

  defp detail(conn, status) do
    assert [%{"detail" => detail} | _rest] = json_response(conn, status)["errors"]
    detail
  end

  # The 200 path's K8s calls, stubbed for a found Secret: the roll
  # forks on the live Secret and rides the env seam when it exists.
  defp stub_roll do
    stub(K8s, :kubeconfig, fn _ref -> {:ok, %{}} end)
    stub(Secret, :get_data, fn _kc, _ns, "app-env" -> {:ok, %{"KEEP" => "1"}} end)
    stub(Deployment, :restart, fn _kc, _ns, "app", _opts -> {:ok, %{}} end)
  end

  test "200: the standard detail document, the marker never rides the wire", %{conn: conn} do
    {user, instance} = member_instance!(status: :running, pin: true)
    pat = ApiPat.mint!(user, ["instances:write"])
    stub_roll()

    conn = patch_restart(conn, pat, instance)

    assert %{"data" => row} = json_response(conn, 200)
    assert row["type"] == "instance"
    assert row["id"] == instance.id
    assert row["attributes"]["status"] == "running"
    refute Map.has_key?(row["attributes"], "restarted_at")

    # The row is the truth: the marker landed, the status did not move.
    reloaded = Instance.get_by_id!(instance.id, authorize?: false)
    assert reloaded.restarted_at
    assert reloaded.status == :running
  end

  describe "the state guard's 400s" do
    for {status, hint} <- @refusals do
      test "#{status} refuses naming the state and the right verb", %{conn: conn} do
        status = unquote(status)
        hint = unquote(hint)
        {user, instance} = member_instance!(status: status)
        pat = ApiPat.mint!(user, ["instances:write"])

        conn = patch_restart(conn, pat, instance)

        assert detail(conn, 400) =~ "cannot restart instance in #{status} state"
        assert detail(conn, 400) =~ hint
        refute Instance.get_by_id!(instance.id, authorize?: false).restarted_at
      end
    end
  end

  test "400: a drifted Secret refuses with the redeploy copy", %{conn: conn} do
    {user, instance} = member_instance!(status: :running, pin: true, env: %{"KEEP" => "1"})
    pat = ApiPat.mint!(user, ["instances:write"])

    stub(K8s, :kubeconfig, fn _ref -> {:ok, %{}} end)

    stub(Secret, :get_data, fn _kc, _ns, "app-env" ->
      {:error, %K8s.Error{status_code: 404, reason: :not_found, message: "absent"}}
    end)

    conn = patch_restart(conn, pat, instance)

    assert detail(conn, 400) =~ "the instance's live env Secret is missing"
    assert detail(conn, 400) =~ "redeploy to repair"
    refute Instance.get_by_id!(instance.id, authorize?: false).restarted_at
  end

  test "400: an unreachable cluster refuses honestly", %{conn: conn} do
    {user, instance} = member_instance!(status: :running, pin: true)
    pat = ApiPat.mint!(user, ["instances:write"])

    stub(K8s, :kubeconfig, fn _ref ->
      {:error, %K8s.Error{status_code: 503, reason: :unavailable, message: "down"}}
    end)

    conn = patch_restart(conn, pat, instance)

    assert detail(conn, 400) =~ "the cluster is unreachable, nothing was changed"
    refute Instance.get_by_id!(instance.id, authorize?: false).restarted_at
  end

  # A sequential double submit cannot meet the lock's stale-record
  # refusal: every PATCH re-reads the row inside Ash.bulk_update
  # (ash_json_api's update flow), so the second request always carries
  # the fresh version, and a second restart is legal anyway (the
  # guard admits :running and the row stays :running). The refusal is
  # a genuine concurrent race's outcome, which one conn-test
  # transaction cannot produce (a second real transaction would hang
  # on the first request's row lock), and which the resource suite
  # pins deterministically ("a racing second restart refuses on the
  # optimistic lock", in instance/restart_test.exs).
  test "a double submit is two legal restarts, each answering 200", %{conn: conn} do
    {user, instance} = member_instance!(status: :running, pin: true)
    pat = ApiPat.mint!(user, ["instances:write"])
    stub_roll()

    assert json_response(patch_restart(conn, pat, instance), 200)
    assert json_response(patch_restart(build_conn(), pat, instance), 200)

    reloaded = Instance.get_by_id!(instance.id, authorize?: false)
    assert reloaded.restarted_at
  end

  # The house wire posture: a non-member's row is 404, the read
  # policy filters it out before the update policy can answer
  # Forbidden (the resource-layer test pins the 403). AshJsonApi's
  # PATCH fetch runs the primary read action, and a filter-shaped
  # membership check cannot yield a distinguishable 403 without
  # exposing the row.
  test "a non-member's row is 404, the read policy filters", %{conn: conn} do
    {_owner, instance} = member_instance!(status: :running, pin: true)
    {_other_org, stranger} = BillingFixtures.grant_free_org!()
    pat = ApiPat.mint!(stranger, ["instances:write"])

    conn = patch_restart(conn, pat, instance)

    assert %{"errors" => [%{"status" => "404"}]} = json_response(conn, 404)
  end

  test "403: a read-only token is refused by the scope gate", %{conn: conn} do
    {user, instance} = member_instance!(status: :running, pin: true)
    pat = ApiPat.mint!(user, ["instances:read"])

    conn = patch_restart(conn, pat, instance)

    assert %{"errors" => [error]} = json_response(conn, 403)
    assert error["detail"] == "token is missing the required scope instances:write"
  end

  test "the route is instances:write, a write token succeeds", %{conn: conn} do
    {user, instance} = member_instance!(status: :running, pin: true)
    pat = ApiPat.mint!(user, ["instances:write"])
    stub_roll()

    conn = patch_restart(conn, pat, instance)

    assert json_response(conn, 200)
  end
end
