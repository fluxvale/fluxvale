defmodule FluxValeWeb.InstanceLive.IndexTest do
  @moduledoc false

  # The list surface (#74): owner-scoped rows, streamed, live via the
  # instances:<id> broadcasts. No K8s here — the reconciler's funnel is
  # a DB write, and its notification is what the view rides.

  use FluxValeWeb.ConnCase, async: true

  import FluxVale.TestSupport.NoK8sLeaks
  import Phoenix.LiveViewTest

  alias FluxVale.Accounts
  alias FluxVale.Accounts.Membership
  alias FluxVale.Events
  alias FluxVale.Infrastructure.Instance
  alias FluxVale.Infrastructure.Operations.InstanceK8s
  alias FluxVale.TestSupport.InstanceFixtures
  alias FluxVale.TestSupport.SessionHelpers

  require Ash.Query

  setup %{conn: conn} do
    {user, conn} = SessionHelpers.user_with_session(conn)
    version = InstanceFixtures.app_version!()
    InstanceFixtures.local_cluster!()
    {:ok, user: user, conn: conn, version: version}
  end

  defp create_instance!(version, user) do
    Instance.create!(%{name: "Inst #{System.unique_integer()}", app_version_id: version.id},
      actor: user
    )
  end

  test "lists only the actor's instances", %{conn: conn, user: user, version: version} do
    mine = create_instance!(version, user)

    other = SessionHelpers.user!()
    theirs = create_instance!(version, other)

    {:ok, view, _html} = live(conn, ~p"/instances")

    assert has_element?(view, "#instances-#{mine.id}", mine.name)
    refute has_element?(view, "#instances-#{theirs.id}")
  end

  test "the empty state renders when there are none", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/instances")

    assert has_element?(view, "[data-testid='instances-empty']")
  end

  # The chrome's active-nav mechanism, end to end: NavSection's on_mount
  # (router-pinned on the authenticated live_session) resolves the
  # section, the view passes it through, and exactly the section's link
  # carries the round-3 amber underline.
  test "the chrome marks Instances active and its siblings quiet", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/instances")

    class_by_label =
      html
      |> LazyHTML.from_fragment()
      # The header's own links: the user menu's folded rows hang deeper
      # inside this nav (li > details), so the selector stays shallow.
      |> LazyHTML.query("nav[aria-label='Primary'] > ul > li > a")
      |> Enum.map(fn link ->
        text =
          link
          |> LazyHTML.text()
          |> String.trim()

        class =
          link
          |> LazyHTML.attribute("class")
          |> List.first()

        {text, class}
      end)
      |> Map.new()

    assert class_by_label["Instances"] =~ "after:bg-focus"
    # Exact token, not a substring (text-ink ⊂ text-ink-muted).
    assert "text-ink" in String.split(class_by_label["Instances"], " ")
    refute class_by_label["Catalog"] =~ "after:bg-focus"
    # Billing left the row for the account menu (#467); Feedback took
    # the sibling seat and never marks (no nav_section).
    refute class_by_label["Feedback"] =~ "after:bg-focus"
  end

  test "a status broadcast updates the row in place — app name intact", %{
    conn: conn,
    user: user,
    version: version
  } do
    instance = create_instance!(version, user)
    app = Ash.load!(version, :app, authorize?: false).app

    {:ok, view, html} = live(conn, ~p"/instances")

    assert has_element?(view, "[data-testid=status-badge]", "Submitted")

    assert has_element?(
             view,
             "[data-testid='instance-status-message']",
             "Setup will begin shortly"
           )

    assert html =~ app.name

    # A real system write (the reconciler's funnel) — the notification's
    # record carries no loaded relationships, so the view reloads the
    # row's app before re-streaming.
    running = InstanceFixtures.walk_to!(instance, :running)
    InstanceK8s.update_status(running, :running, "All replicas ready")

    updated_html = render(view)

    assert has_element?(view, "[data-testid=status-badge]", "Running")
    assert has_element?(view, "#instances-#{running.id}", running.slug)
    assert updated_html =~ app.name
    # #179: settled rows are quiet — the raw status_message ("All
    # replicas ready") never renders, and running rows carry no
    # message line at all.
    refute updated_html =~ "All replicas ready"
    refute has_element?(view, "#instances-#{running.id} [data-testid='instance-status-message']")
    refute_k8s_terms(updated_html)
  end

  test "a trailing update broadcast for a deleted row is a no-op", %{
    conn: conn,
    user: user,
    version: version
  } do
    instance = create_instance!(version, user)
    {:ok, view, _html} = live(conn, ~p"/instances")

    Instance.delete(instance.id, actor: user)

    # The exact interleaving the re-read exists for: an update_status
    # notification for a row teardown already deleted. The destroy
    # clause handles the page exit; this arm must not raise. Sent
    # straight to the view — the destroy clause's unsubscribe-on-destroy
    # makes a real dispatch racy, and the handler is what this pin
    # owns.
    notification = %Ash.Notifier.Notification{
      resource: Instance,
      action: %{name: :update_status},
      data: instance
    }

    send(view.pid, notification)

    refute has_element?(view, "#instances-#{instance.id}")
  end

  test "a destroy broadcast removes the row", %{conn: conn, user: user, version: version} do
    instance = create_instance!(version, user)
    {:ok, view, _html} = live(conn, ~p"/instances")

    # Never deployed — delete hard-deletes synchronously; the destroy
    # notification is the delete path's own broadcast.
    Instance.delete(instance.id, actor: user)

    refute has_element?(view, "#instances-#{instance.id}")
    assert has_element?(view, "[data-testid='instances-empty']")
  end

  # #179: a failed deploy's row shows the friendly failure copy — the
  # verbatim operator message stays on the row, never in the list.
  test "an errored instance lists friendly failure copy, no operator detail", %{
    conn: conn,
    user: user,
    version: version
  } do
    instance = create_instance!(version, user)
    deployed = InstanceFixtures.walk_to!(instance, :running)

    InstanceK8s.update_status(
      deployed,
      :error,
      "Deploy failed: resourcequotas is forbidden: User system:serviceaccount cannot create",
      :deploy_failed
    )

    {:ok, view, html} = live(conn, ~p"/instances")

    assert has_element?(view, "#instances-#{instance.id}", "Failed")
    assert has_element?(view, "[data-testid='instance-status-message']", "We hit a snag")
    refute html =~ "resourcequotas"
    refute_k8s_terms(html)
  end

  # #196: the list row says the loss out loud — a lost instance is not a
  # settled quiet state like running/stopped.
  test "a lost instance lists the billing-stopped copy", %{
    conn: conn,
    user: user,
    version: version
  } do
    instance = create_instance!(version, user)
    deployed = InstanceFixtures.walk_to!(instance, :running)

    InstanceK8s.update_status(deployed, :lost, "Namespace gone from cluster")

    {:ok, view, html} = live(conn, ~p"/instances")

    assert has_element?(view, "#instances-#{instance.id}", "Lost")

    assert has_element?(
             view,
             "[data-testid='instance-status-message']",
             "billing has been stopped"
           )

    refute_k8s_terms(html)
  end

  # A :restoring row's row-language contract: the badge speaks, the
  # message line does NOT — :restoring is deliberately outside the
  # explicit copy list (ADR-0037: the state owns the show page; the
  # row's job is the badge). Pins the exclusion so a predicate polarity
  # flip can't silently add the app's longest copy back (hostile-339 F1).
  test "a restoring row shows the badge only — no status message", %{
    conn: conn,
    user: user,
    version: version
  } do
    instance = create_instance!(version, user)
    deployed = InstanceFixtures.walk_to!(instance, :running)

    InstanceK8s.update_status(deployed, :restoring, nil)

    {:ok, view, html} = live(conn, ~p"/instances")

    assert has_element?(view, "#instances-#{instance.id}", "Restoring")
    refute has_element?(view, "#instances-#{instance.id} [data-testid='instance-status-message']")
    refute html =~ "putting one of your backups back in place"
  end

  # #179's status tick on the list: re-streams in-flight rows without
  # any broadcast, and drops tracking for rows that left the stream.
  test "the status tick re-streams in-flight rows and ignores settled ones", %{
    conn: conn,
    user: user,
    version: version
  } do
    in_flight = create_instance!(version, user)
    settled = create_instance!(version, user)
    deploying = InstanceFixtures.walk_to!(in_flight, :deploying)
    InstanceFixtures.walk_to!(settled, :running)

    # Mount after the writes — the tick is the only thing that can move
    # the in-flight row's derived copy now.
    {:ok, view, _html} = live(conn, ~p"/instances")

    assert has_element?(view, "#instances-#{deploying.id}", "Provisioning")

    # A broadcast landing in-flight exercises the tracking put arm.
    InstanceK8s.update_status(deploying, :starting, nil)

    send(view.pid, :status_tick)

    html = render(view)

    assert has_element?(view, "#instances-#{deploying.id}", "Starting")
    assert has_element?(view, "[data-testid='instance-status-message']", "Starting it up")
    assert has_element?(view, "#instances-#{settled.id}", "Running")
    refute_k8s_terms(html)

    # A destroyed row leaves the stream; its id survives in the tick's
    # tracking until the next tick's read miss drops it — no crash.
    Instance.delete(deploying.id, actor: user)

    send(view.pid, :status_tick)

    refute has_element?(view, "#instances-#{deploying.id}")
    assert has_element?(view, "#instances-#{settled.id}", "Running")
  end

  # #996: the create the API route runs reaches an already-open index.
  # No session held the new row's per-instance topic — the org's
  # collection topic carries the create, the re-read under the actor
  # joins the stream, and the empty state flips.
  test "an instance created after mount appears without a reload", %{
    conn: conn,
    user: user,
    version: version
  } do
    {:ok, view, _html} = live(conn, ~p"/instances")
    assert has_element?(view, "[data-testid='instances-empty']")

    # The exact action POST /api/v1/instances runs.
    instance = InstanceFixtures.instance!(version, user)

    # No remount: the broadcast re-streams the row, the count follows.
    assert has_element?(view, "#instances-#{instance.id}", instance.name)
    refute has_element?(view, "[data-testid='instances-empty']")
  end

  # CodeRabbit round: the mount query is newest-first, so a fresh row
  # joins the TOP of the list — an append would read as oldest-last
  # until the next reload.
  test "a create joins the top of the newest-first list", %{
    conn: conn,
    user: user,
    version: version
  } do
    older = InstanceFixtures.instance!(version, user)
    {:ok, view, _html} = live(conn, ~p"/instances")

    assert has_element?(view, "#instances-#{older.id}", older.name)

    newer = InstanceFixtures.instance!(version, user)

    html = render(view)

    rows =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-testid='instance-row']")

    first_row = Enum.at(rows, 0)
    second_row = Enum.at(rows, 1)

    assert LazyHTML.text(first_row) =~ newer.name
    assert LazyHTML.text(second_row) =~ older.name
  end

  # Duplicate creates absorb: the known-id guard skips the second
  # per-instance subscribe (Phoenix.PubSub.subscribe is not idempotent —
  # a second one would double-deliver every later broadcast) and the
  # count cannot re-increment past one row.
  test "a duplicate create notification does not double-count", %{
    conn: conn,
    user: user,
    version: version
  } do
    {:ok, view, _html} = live(conn, ~p"/instances")

    instance = InstanceFixtures.instance!(version, user)
    assert has_element?(view, "#instances-#{instance.id}", instance.name)

    {:ok, org} = Accounts.personal_org_for_user(user.id, authorize?: false)

    # The dashboard suite's hand-built shape — the same notification twice.
    notification = %Ash.Notifier.Notification{
      resource: Instance,
      action: %{name: :create},
      data: %{id: instance.id}
    }

    topic = Events.instance_org_topic(org.id)
    Phoenix.PubSub.broadcast(FluxVale.PubSub, topic, notification)
    Phoenix.PubSub.broadcast(FluxVale.PubSub, topic, notification)

    html = render(view)
    assert has_element?(view, "#instances-#{instance.id}", instance.name)
    refute has_element?(view, "[data-testid='instances-empty']")

    rows =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-testid='instance-row']")

    assert Enum.count(rows) == 1

    # The known-id arm's miss: a third duplicate queues AHEAD of the
    # destroy broadcast, so when the view processes it the row is
    # already gone — a no-op, never a resurrection. The destroy clause
    # then drops the row and the count follows.
    Phoenix.PubSub.broadcast(FluxVale.PubSub, topic, notification)
    Instance.delete(instance.id, actor: user)

    refute has_element?(view, "#instances-#{instance.id}")
    assert has_element?(view, "[data-testid='instances-empty']")
  end

  # The known-id arm's miss: the row is already streamed when the
  # actor's read of it starts refusing (the membership lapses while
  # the page stays open), and a trailing duplicate create reads back
  # denied — a no-op that keeps the last rendered state (the
  # stale-page posture, never a re-render from the notification).
  test "a duplicate create for a row the actor can no longer read keeps the last state", %{
    conn: conn,
    user: user,
    version: version
  } do
    instance = InstanceFixtures.instance!(version, user)
    {:ok, view, html} = live(conn, ~p"/instances")
    assert html =~ instance.name

    # Test precondition (mirroring seeds): the membership lapses while
    # the page stays open, so the re-read under the actor denies.
    {:ok, org} = Accounts.personal_org_for_user(user.id, authorize?: false)

    [membership] =
      Membership
      |> Ash.Query.filter(user_id == ^user.id and organization_id == ^org.id)
      |> Ash.read!(authorize?: false)

    Membership.destroy!(membership, authorize?: false)

    notification = %Ash.Notifier.Notification{
      resource: Instance,
      action: %{name: :create},
      data: %{id: instance.id}
    }

    Phoenix.PubSub.broadcast(
      FluxVale.PubSub,
      Events.instance_org_topic(org.id),
      notification
    )

    assert render(view) =~ instance.name
    assert has_element?(view, "#instances-#{instance.id}")
  end

  # The tenant boundary's forged-delivery arm: a create notification
  # onto this org's topic whose id does not read back under the actor
  # (a foreign or forged row) is a miss — nothing renders.
  test "a forged create notification for a foreign instance renders nothing", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} = live(conn, ~p"/instances")

    {:ok, org} = Accounts.personal_org_for_user(user.id, authorize?: false)

    notification = %Ash.Notifier.Notification{
      resource: Instance,
      action: %{name: :create},
      data: %{id: Ash.UUID.generate()}
    }

    Phoenix.PubSub.broadcast(
      FluxVale.PubSub,
      Events.instance_org_topic(org.id),
      notification
    )

    refute has_element?(view, "[data-testid='instance-row']")
    assert has_element?(view, "[data-testid='instances-empty']")
  end

  # The tenant boundary's stale-subscriber arm: the mount-time topic
  # outlives the membership — the notification still lands, but the
  # re-read under the (now non-member) actor denies, and nothing
  # renders. Degraded to a stale page, never a leaked row.
  test "a create after the actor's membership was removed renders nothing", %{
    conn: conn,
    user: user,
    version: version
  } do
    {:ok, view, _html} = live(conn, ~p"/instances")
    {:ok, org} = Accounts.personal_org_for_user(user.id, authorize?: false)

    # Test precondition (mirroring seeds): drop the membership outside
    # authorization so the org row is gone while the mounted session
    # keeps its subscription.
    [membership] =
      Membership
      |> Ash.Query.filter(user_id == ^user.id and organization_id == ^org.id)
      |> Ash.read!(authorize?: false)

    Membership.destroy!(membership, authorize?: false)

    # The create runs as a second user past authorization — the point
    # is the broadcast on the still-subscribed org topic, not who wrote
    # it.
    other = SessionHelpers.user!()

    Instance.create!(
      %{name: "After Removal", app_version_id: version.id, organization_id: org.id},
      actor: other,
      authorize?: false
    )

    refute has_element?(view, "[data-testid='instance-row']")
    assert has_element?(view, "[data-testid='instances-empty']")
  end
end
