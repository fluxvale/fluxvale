defmodule FluxVale.Infrastructure.InstancePubSubTest do
  @moduledoc false

  # The #74 broadcast contract: every status-writing action publishes the
  # record on instances:<id> — the LiveView surfaces' single source of
  # liveness. Funnel actions plus the direct writers, and teardown's
  # destroy (the one change that never passes through the funnel).

  use FluxVale.DataCase, async: true
  use Mimic

  alias FluxVale.Accounts
  alias FluxVale.Clients.K8s
  alias FluxVale.Identity.User
  alias FluxVale.Infrastructure.Instance
  alias FluxVale.Infrastructure.Operations.InstanceK8s
  alias FluxVale.TestSupport.InstanceFixtures

  setup do
    version = InstanceFixtures.app_version!()
    InstanceFixtures.local_cluster!()

    user = User.create!("pubsub-#{System.unique_integer()}@fluxvale.com", %{}, authorize?: false)

    instance = Instance.create!(%{name: "PubSub", app_version_id: version.id}, actor: user)

    {:ok, instance: instance, user: user, version: version}
  end

  test "update_status publishes the updated record", %{instance: instance} do
    starting = InstanceFixtures.walk_to!(instance, :starting)

    Phoenix.PubSub.subscribe(FluxVale.PubSub, "instances:#{instance.id}")

    {:ok, running} = InstanceK8s.update_status(starting, :running, "Ready")

    assert_received %Ash.Notifier.Notification{data: notified, action: %{name: :update_status}}
    assert notified.id == running.id
    assert notified.status == :running
  end

  test "deploy publishes (the direct :deploying write)", %{instance: instance, user: user} do
    Phoenix.PubSub.subscribe(FluxVale.PubSub, "instances:#{instance.id}")

    # Inline testing executes the enqueued trigger in-process; an erroring
    # kubeconfig stub makes the K8s leg fail deterministically, so the
    # funnel's :error write also publishes — also on-topic.
    stub(K8s, :kubeconfig, fn nil -> {:error, :no_kubeconfig} end)

    {:ok, deploying} = Instance.deploy(instance, actor: user)

    assert_receive %Ash.Notifier.Notification{data: notified, action: %{name: :deploy}}
    assert notified.id == deploying.id

    assert_receive %Ash.Notifier.Notification{
                     data: %{status: :error},
                     action: %{name: :update_status}
                   },
                   1_000
  end

  test "destroy publishes — teardown's hard delete is observable", %{
    instance: instance,
    user: user
  } do
    Phoenix.PubSub.subscribe(FluxVale.PubSub, "instances:#{instance.id}")

    # Never deployed: delete hard-deletes the row synchronously.
    Instance.delete(instance.id, actor: user)

    assert_receive %Ash.Notifier.Notification{action: %{name: :destroy}, data: notified}
    assert notified.id == instance.id
  end

  # #996: the create is the one change a list cannot see — it rides the
  # org's collection topic, not the new row's per-instance one. The
  # subscription is a LITERAL string on purpose: the pinned literal is
  # what proves the DSL output and FluxVale.Events' builders agree.
  test "create publishes on the org topic", %{user: user, version: version} do
    {:ok, org} = Accounts.personal_org_for_user(user.id, authorize?: false)

    Phoenix.PubSub.subscribe(FluxVale.PubSub, "instances:org:#{org.id}")

    created = Instance.create!(%{name: "Created", app_version_id: version.id}, actor: user)

    assert_received %Ash.Notifier.Notification{data: notified, action: %{name: :create}}
    assert notified.id == created.id
    assert notified.organization_id == org.id
  end

  # #996's topic-scoping proof: delivery is org-scoped by topic, and
  # local PubSub delivery is synchronous to the mailbox, so absence
  # after the foreign org's create is a deterministic no-sleep refute.
  test "a create in another org does not reach this org's topic", %{
    user: user,
    version: version
  } do
    {:ok, org} = Accounts.personal_org_for_user(user.id, authorize?: false)
    Phoenix.PubSub.subscribe(FluxVale.PubSub, "instances:org:#{org.id}")

    # A second user's org — built the same way the setup builds its user.
    other = User.create!("pubsub-#{System.unique_integer()}@fluxvale.com", %{}, authorize?: false)

    Instance.create!(%{name: "Foreign Org", app_version_id: version.id}, actor: other)

    refute_received %Ash.Notifier.Notification{}
  end

  # #996 slice 3: the member toggles publish on the per-instance topic —
  # the show page's generic clause re-reads on any instance notification,
  # so these three lines are the whole fix. The setup instance is
  # :pending with no namespace: set_exposure's cluster apply is
  # conditional on cluster_managed? and update_env's row-only statuses
  # reach no cluster, so no K8s stub is needed here.
  test "set_always_on publishes on the instance topic", %{instance: instance, user: user} do
    Phoenix.PubSub.subscribe(FluxVale.PubSub, "instances:#{instance.id}")

    {:ok, updated} = Instance.set_always_on(instance, %{always_on: true}, actor: user)

    assert_received %Ash.Notifier.Notification{data: notified, action: %{name: :set_always_on}}
    assert notified.id == updated.id
    assert notified.always_on == true
  end

  test "set_exposure publishes on the instance topic", %{instance: instance, user: user} do
    Phoenix.PubSub.subscribe(FluxVale.PubSub, "instances:#{instance.id}")

    {:ok, updated} = Instance.set_exposure(instance, %{exposure: :private}, actor: user)

    assert_received %Ash.Notifier.Notification{data: notified, action: %{name: :set_exposure}}
    assert notified.id == updated.id
    assert notified.exposure == :private
  end

  test "update_env publishes on the instance topic", %{instance: instance, user: user} do
    Phoenix.PubSub.subscribe(FluxVale.PubSub, "instances:#{instance.id}")

    # :update_env has no code-interface define (the JSON:API route
    # reaches the action directly) — the update_env behavior suite's
    # invocation shape.
    {:ok, _updated} =
      instance
      |> Ash.Changeset.for_update(:update_env, %{set: %{"KEY" => "value"}, remove: []},
        actor: user
      )
      |> Ash.update()

    assert_received %Ash.Notifier.Notification{data: notified, action: %{name: :update_env}}
    assert notified.id == instance.id
  end
end
