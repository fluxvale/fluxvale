defmodule FluxVale.Infrastructure.AccessDomain.ServingPlanesTest do
  @moduledoc false

  # #935: the domain row's own serving planes — `public_serving` and
  # `private_serving` lift the per-instance rule in InstanceEnvDerived
  # to the domain, so the row answers which carriers have a live
  # instance under it. The gateway claim stays out of the private arm:
  # the custom_domain tool reads the claim from the gateway row it
  # already fetches; here the pairing row alone is the attachment gate.

  use FluxVale.DataCase, async: true
  use Mimic

  alias FluxVale.Clients.K8s
  alias FluxVale.Infrastructure.AccessDomain
  alias FluxVale.Infrastructure.AccessRoute
  alias FluxVale.Infrastructure.Operations.EdgeRoutes
  alias FluxVale.Infrastructure.Operations.RenderAccessDNS
  alias FluxVale.TestSupport.AccessFixtures
  alias FluxVale.TestSupport.BillingFixtures
  alias FluxVale.TestSupport.InstanceFixtures

  setup do
    verify_on_exit!()

    stub(Kubereq, :attach, fn req, _opts -> req end)

    stub(Kubereq, :apply, fn _req, manifest, _fm ->
      {:ok, %{status: 201, body: manifest}}
    end)

    stub(K8s, :kubeconfig, fn -> {:ok, %{}} end)
    stub(K8s, :kubeconfig, fn _ref -> {:ok, %{}} end)
    stub(RenderAccessDNS, :call, fn -> :ok end)
    stub(RenderAccessDNS, :call, fn _opts -> :ok end)

    # The suspend test's funnel runs the domain-scoped edge removals
    # for its serving instance — the shared seam, default success (the
    # changes_test posture). The gateway claim's unclaim is a no-op
    # here: the org holds no gateway.
    stub(EdgeRoutes, :apply_access_none_for_domain, fn _kc, _instance, _domain -> :ok end)
    stub(EdgeRoutes, :apply_public_none_for_domain, fn _kc, _instance, _domain -> :ok end)

    :ok
  end

  test "a public instance's address under a verified domain serves publicly" do
    {org, owner} = funded_org!()
    domain = AccessFixtures.verified_domain!(org)
    instance = AccessFixtures.public_instance!(org, owner)
    AccessFixtures.mint_hostname!(instance, domain, "app")

    loaded = load_planes!(domain)

    assert loaded.public_serving == true
    assert loaded.private_serving == false
  end

  test "a private instance's address never serves publicly" do
    {org, owner} = funded_org!()
    domain = AccessFixtures.verified_domain!(org)
    instance = AccessFixtures.private_instance!(org, owner)
    AccessFixtures.mint_hostname!(instance, domain, "app")

    loaded = load_planes!(domain)

    assert loaded.public_serving == false
    assert loaded.private_serving == false
  end

  test "an attached private instance's address serves privately" do
    {org, owner} = funded_org!()
    domain = AccessFixtures.verified_domain!(org)
    instance = AccessFixtures.private_instance!(org, owner)
    AccessFixtures.mint_hostname!(instance, domain, "app")
    gateway = AccessFixtures.gateway!(org)

    AccessRoute.create!(
      %{gateway_id: gateway.id, instance_id: instance.id, route_key: "8443"},
      authorize?: false
    )

    loaded = load_planes!(domain)

    assert loaded.private_serving == true
    assert loaded.public_serving == false
  end

  test "an unattached private instance's address does not serve privately" do
    {org, owner} = funded_org!()
    domain = AccessFixtures.verified_domain!(org)
    instance = AccessFixtures.private_instance!(org, owner)
    AccessFixtures.mint_hostname!(instance, domain, "app")

    loaded = load_planes!(domain)

    assert loaded.public_serving == false
    assert loaded.private_serving == false
  end

  test "a needs_attention domain stays routable on both planes" do
    {org, owner} = funded_org!()
    domain = AccessFixtures.needs_attention_domain!(org)

    public = AccessFixtures.public_instance!(org, owner)
    AccessFixtures.mint_hostname!(public, domain, "app")

    private = AccessFixtures.private_instance!(org, owner)
    AccessFixtures.mint_hostname!(private, domain, "git")
    gateway = AccessFixtures.gateway!(org)

    AccessRoute.create!(
      %{gateway_id: gateway.id, instance_id: private.id, route_key: "8443"},
      authorize?: false
    )

    loaded = load_planes!(domain)

    assert loaded.public_serving == true
    assert loaded.private_serving == true
  end

  test "a suspended domain answers false on both planes" do
    {org, owner} = funded_org!()
    domain = AccessFixtures.verified_domain!(org)
    instance = AccessFixtures.public_instance!(org, owner)
    AccessFixtures.mint_hostname!(instance, domain, "app")

    # The funnel is system-only; authorize?: false is the
    # test-precondition posture. The hostname row survives the
    # suspension — the STATE gate, not a missing row, answers false.
    suspended = AccessDomain.mark_suspended!(domain, authorize?: false)

    loaded = load_planes!(suspended)

    assert loaded.public_serving == false
    assert loaded.private_serving == false
  end

  test "a pending domain answers false on both planes" do
    {org, _owner} = funded_org!()
    domain = AccessFixtures.custom_domain!(org)

    loaded = load_planes!(domain)

    assert loaded.public_serving == false
    assert loaded.private_serving == false
  end

  test "the platform row answers false on both planes" do
    {org, _owner} = funded_org!()
    base = Application.fetch_env!(:flux_vale, :instances_base_domain)

    domain =
      AccessDomain.mint_platform!(%{domain: base, organization_id: org.id}, authorize?: false)

    loaded = load_planes!(domain)

    assert loaded.public_serving == false
    assert loaded.private_serving == false
  end

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  # Instances ride the real create action, so the org needs its funded
  # wallet and the cluster row (the InstanceEnvDerived tests' posture).
  defp funded_org! do
    {org, owner} = BillingFixtures.grant_free_org!()
    {^org, _wallet} = BillingFixtures.funded_wallet!(org: org)
    InstanceFixtures.local_cluster!()

    {org, owner}
  end

  defp load_planes!(domain) do
    Ash.load!(domain, [:public_serving, :private_serving], authorize?: false)
  end
end
