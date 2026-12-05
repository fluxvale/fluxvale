defmodule FluxValeWeb.OrganizationLive.HomeTest do
  @moduledoc false

  # The org home (#276): the switcher rows' target — header, the org's
  # instances, wallet balance, member count, and the owner-only Settings
  # link. Slug-keyed mount; unknown and non-member read identically.

  use FluxValeWeb.ConnCase, async: true

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias FluxVale.Accounts.Membership
  alias FluxVale.Accounts.Organization
  alias FluxVale.Billing
  alias FluxVale.Events
  alias FluxVale.Infrastructure.Instance
  alias FluxVale.Infrastructure.Operations.InstanceK8s
  alias FluxVale.TestSupport.AccountsFixtures
  alias FluxVale.TestSupport.InstanceFixtures
  alias FluxVale.TestSupport.SessionHelpers

  require Ash.Query

  setup %{conn: conn} do
    {user, conn} = SessionHelpers.user_with_session(conn)
    InstanceFixtures.local_cluster!()

    # S5: the personal org no longer renders org pages (its URLs
    # redirect to the account surfaces) — the org-home tests ride a real
    # org the actor owns.
    %{user: user, conn: conn, org: AccountsFixtures.owned_org!(user)}
  end

  test "a member sees the org header, member count, and the switcher naming the org", %{
    conn: conn,
    org: org
  } do
    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")

    assert has_element?(view, "[data-testid='org-name']", org.name)
    assert has_element?(view, "[data-testid='org-slug']", org.slug)
    assert has_element?(view, "[data-testid='member-count']", "1 member")

    # current_org rides the layout: the closed switcher names the org,
    # and the panel's one row is the personal org, labeled Personal —
    # username (#285 T6).
    assert has_element?(view, "[data-testid='org-switcher-button'] span", org.name)
    assert has_element?(view, "[data-testid='org-switcher-panel'] a", "Personal")
  end

  test "a member sees the org's instances as cards", %{conn: conn, org: org} do
    version = InstanceFixtures.app_version!()
    instance = org_instance!(org, version, "Org Inst")
    app = Ash.load!(version, :app, authorize?: false).app

    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")

    assert has_element?(
             view,
             "[data-testid='instance-row'][href='/instances/#{instance.id}']",
             instance.name
           )

    assert has_element?(view, "[data-testid='instance-row']", app.name)
    # Fresh instance: the #179 vocabulary's creation label.
    assert has_element?(view, "[data-testid='status-badge']", "Submitted")
    refute has_element?(view, "[data-testid='instances-empty']")
  end

  test "instances and the wallet are org-scoped — the URL org's, never another org's", %{
    conn: conn,
    user: user,
    org: org
  } do
    version = InstanceFixtures.app_version!()
    org_instance = org_instance!(org, version, "Org A Inst")

    # The discriminating case (the org billing view's two-org pattern):
    # the SAME actor owns a second org with its own instance, so "the
    # URL's org" and "the actor's other org" are different rows. An
    # action create can't land there (SetOrganizationFromActor pins
    # every create to the actor's personal org), so both org instances
    # ride Ash.seed! — the sanctioned escape for states actions can't
    # produce.
    other = team_org!(user)
    other_instance = org_instance!(other, version, "Org B Inst")

    # Distinct wallet amounts per org (the billing view's shape) — the
    # fixture orgs have no JIT grant, so each wallet starts at zero.
    {:ok, org_wallet} = Billing.ensure_wallet(org)
    {:ok, _grant} = Billing.grant_credits(org_wallet, 11_100)

    {:ok, other_wallet} = Billing.ensure_wallet(other)
    {:ok, _grant} = Billing.grant_credits(other_wallet, 22_200)

    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")

    assert has_element?(
             view,
             "[data-testid='instance-row'][href='/instances/#{org_instance.id}']"
           )

    refute has_element?(view, "[data-testid='instance-row']", other_instance.name)

    # The org page bills the URL org's wallet.
    assert has_element?(view, "[data-testid='wallet-balance']", "$111.00")
    refute has_element?(view, "[data-testid='wallet-balance']", "$222.00")

    # And the other org's page is the mirror image — its instance and
    # its wallet, never this org's.
    {:ok, other_view, _html} = live(conn, ~p"/organizations/#{other.slug}")

    assert has_element?(
             other_view,
             "[data-testid='instance-row'][href='/instances/#{other_instance.id}']"
           )

    refute has_element?(other_view, "[data-testid='instance-row']", org_instance.name)

    assert has_element?(other_view, "[data-testid='wallet-balance']", "$222.00")
    refute has_element?(other_view, "[data-testid='wallet-balance']", "$111.00")
  end

  test "zero instances shows the empty state pointing at the catalog", %{conn: conn, org: org} do
    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")

    assert has_element?(view, "[data-testid='instances-empty']")
    assert has_element?(view, "[data-testid='instances-empty'] a[href='/apps']")
  end

  # The owner's mental model is create then invite (#408 dogfood): the
  # empty state's second line is theirs alone.
  test "an owner sees the invite affordance to the members tab", %{conn: conn, org: org} do
    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")

    assert has_element?(view, "[data-testid='org-invite-link']", "Invite people")

    assert has_element?(
             view,
             "[data-testid='org-invite-link'][href='/organizations/#{org.slug}/settings/members']"
           )
  end

  test "a member sees the catalog line only, no invite affordance", %{conn: conn, user: user} do
    team = team_org!(user)

    {:ok, view, _html} = live(conn, ~p"/organizations/#{team.slug}")

    assert has_element?(view, "[data-testid='instances-empty'] a[href='/apps']")
    refute has_element?(view, "[data-testid='org-invite-link']")
  end

  # A :restoring row's row-language contract, same as the index: the
  # badge speaks, the message line does NOT (ADR-0037; hostile-339 F1 —
  # pins the explicit list's exclusion against a predicate flip).
  test "a restoring org row shows the badge only — no status message", %{
    conn: conn,
    org: org
  } do
    version = InstanceFixtures.app_version!()
    instance = org_instance!(org, version, "Restore Inst")
    walked = InstanceFixtures.walk_to!(instance, :running)
    InstanceK8s.update_status(walked, :restoring, nil)

    {:ok, view, html} = live(conn, ~p"/organizations/#{org.slug}")

    assert has_element?(view, "#instances-#{instance.id}", "Restoring")

    refute has_element?(
             view,
             "#instances-#{instance.id} [data-testid='instance-status-message']"
           )

    refute html =~ "putting one of your backups back in place"
  end

  # The org home is live like the dashboard (hostile-339 F4): a status
  # broadcast re-streams the row in place AND moves the band's balance —
  # a burn change may not leave the facts stale.
  test "a status broadcast re-streams the row and refreshes the balance", %{
    conn: conn,
    org: org
  } do
    version = InstanceFixtures.app_version!()
    instance = org_instance!(org, version, "Live Inst")

    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")

    assert has_element?(view, "[data-testid=status-badge]", "Submitted")

    # The funded-wallet gate: a walk needs credits, and the grant is
    # exactly what the band must pick up on the broadcast's refresh.
    {:ok, wallet} = Billing.ensure_wallet(org)
    {:ok, _grant} = Billing.grant_credits(wallet, 5_000)

    walked = InstanceFixtures.walk_to!(instance, :running)
    InstanceK8s.update_status(walked, :sleeping, nil)

    assert has_element?(view, "#instances-#{instance.id}", "Sleeping")
    # Settled rows are quiet — the badge says enough.
    refute has_element?(
             view,
             "#instances-#{instance.id} [data-testid='instance-status-message']"
           )

    assert has_element?(view, "[data-testid='wallet-balance']", "$50.00")
  end

  # #996 slice 4: the balance band is live on the wallet's own topic —
  # a posting landing after mount (top-up, grant) moves the band
  # without a reload.
  test "a posting after mount moves the balance band without a reload", %{
    conn: conn,
    org: org
  } do
    # The fixture org has no JIT grant — the band starts at exactly zero.
    {:ok, wallet} = Billing.ensure_wallet(org)

    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")
    assert has_element?(view, "[data-testid='wallet-balance']", "$0.00")

    {:ok, _grant} = Billing.grant_credits(wallet, 5_000)

    assert has_element?(view, "[data-testid='wallet-balance']", "$50.00")
  end

  # refresh_facts' denial arm, reached with NO instance read before it:
  # the LedgerEntry notification drives the refresh while the viewing
  # member's membership is already gone — the balance read denies, the
  # band keeps its last-rendered figure, and the page lives (the
  # stale-page posture). Mount → revoke → post sequences the arm; the
  # posting itself must never move the band past the revocation.
  test "a posting past a revocation keeps the org home's last balance figure", %{
    conn: conn,
    org: org,
    user: user
  } do
    {:ok, wallet} = Billing.ensure_wallet(org)

    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")
    assert has_element?(view, "[data-testid='wallet-balance']", "$0.00")

    # Test precondition (mirroring seeds): the viewing member's
    # membership row dies outside authorization while the mounted
    # session keeps its wallet-topic subscription.
    [membership] =
      Membership
      |> Ash.Query.filter(user_id == ^user.id and organization_id == ^org.id)
      |> Ash.read!(authorize?: false)

    Membership.destroy!(membership, authorize?: false)

    # The posting fires the LedgerEntry notification; the driven
    # refresh's balance read denies, so the band keeps $0.00 — never
    # the new $50.00.
    {:ok, _grant} = Billing.grant_credits(wallet, 5_000)

    assert has_element?(view, "[data-testid='wallet-balance']", "$0.00")
    refute has_element?(view, "[data-testid='wallet-balance']", "$50.00")
  end

  # A destroy broadcast removes the row and swaps in the empty state —
  # the phantom-row bug the pre-S6 page had (hostile-339 F4).
  test "a destroy broadcast removes the row and shows the empty state", %{
    conn: conn,
    org: org,
    user: user
  } do
    version = InstanceFixtures.app_version!()

    # Never-deployed shape (no namespace/deployed_at) — `:delete`
    # hard-deletes exactly this shape synchronously; a deployed row goes
    # down the async teardown flow and stays (the index test's posture).
    instance =
      Ash.Seed.seed!(Instance, %{
        name: "Doomed Inst #{System.unique_integer([:positive])}",
        slug: "inst-#{System.unique_integer([:positive])}",
        image: "registry.example.com/org:1",
        port: 3000,
        healthcheck_path: "/",
        status: :pending,
        env_vars: %{},
        app_version_id: version.id,
        organization_id: org.id
      })

    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")

    assert has_element?(view, "#instances-#{instance.id}")

    Instance.delete(instance.id, actor: user)

    refute has_element?(view, "#instances-#{instance.id}")
    assert has_element?(view, "[data-testid='instances-empty']")
  end

  # The exact interleaving the re-read exists for: an update_status
  # notification for a teardown already deleted. The destroy clause
  # handles the page exit; this arm must not raise (the index's mirror).
  test "a trailing update broadcast for a deleted org row is a no-op", %{
    conn: conn,
    org: org,
    user: user
  } do
    version = InstanceFixtures.app_version!()

    instance =
      Ash.Seed.seed!(Instance, %{
        name: "Ghost Inst #{System.unique_integer([:positive])}",
        slug: "inst-#{System.unique_integer([:positive])}",
        image: "registry.example.com/org:1",
        port: 3000,
        healthcheck_path: "/",
        status: :pending,
        env_vars: %{},
        app_version_id: version.id,
        organization_id: org.id
      })

    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")

    Instance.delete(instance.id, actor: user)

    # Sent straight to the view: the destroy clause's
    # unsubscribe-on-destroy makes a real dispatch racy, and the
    # handler is what this pin owns.
    notification = %Ash.Notifier.Notification{
      resource: Instance,
      action: %{name: :update_status},
      data: instance
    }

    send(view.pid, notification)

    refute has_element?(view, "#instances-#{instance.id}")
    assert has_element?(view, "[data-testid='instances-empty']")
  end

  test "the wallet summary shows the org balance", %{conn: conn, org: org} do
    {:ok, wallet} = Billing.ensure_wallet(org)

    # The fixture org has no JIT grant, so the balance starts at exactly
    # zero and the arithmetic below owns itself.
    {:ok, _grant} = Billing.grant_credits(wallet, 10_000)
    {:ok, _debit} = Billing.debit_wallet(wallet, 250_000)

    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")

    # 10_000¢ − 25¢ = 9_975¢
    assert has_element?(view, "[data-testid='wallet-balance']", "$99.75")
  end

  test "a negative balance renders with a minus sign", %{conn: conn, org: org} do
    {:ok, wallet} = Billing.ensure_wallet(org)

    {:ok, _grant} = Billing.grant_credits(wallet, 10_000)
    # 200_000_000 µ¢ = 20_000¢ against a 10_000¢ grant — posting never
    # checks the balance, so the ledger lands at −10_000¢.
    {:ok, _debit} = Billing.debit_wallet(wallet, 200_000_000)

    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")

    assert has_element?(view, "[data-testid='wallet-balance']", "-$100.00")
  end

  test "the owner sees the Settings link", %{conn: conn, org: org} do
    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")

    assert has_element?(view, "[data-testid='org-settings-link']", "Settings")

    assert has_element?(
             view,
             "[data-testid='org-settings-link'][href='/organizations/#{org.slug}/settings']"
           )
  end

  test "a :member does not see the Settings link", %{conn: conn, user: user} do
    team = team_org!(user)

    {:ok, view, _html} = live(conn, ~p"/organizations/#{team.slug}")

    assert has_element?(view, "[data-testid='org-name']", team.name)
    assert has_element?(view, "[data-testid='member-count']", "2 members")
    refute has_element?(view, "[data-testid='org-settings-link']")
  end

  test "an unknown slug redirects home with a flash", %{conn: conn} do
    case live(conn, ~p"/organizations/nope") do
      {:ok, view, _html} ->
        assert_redirect(view, ~p"/")

      # push_navigate in mount surfaces as live_redirect from live/2
      {:error, {:live_redirect, %{to: to} = redirect}} ->
        assert to == ~p"/"
        assert redirect[:flash]["error"] == "Organization not found."
    end
  end

  test "a non-member reads the same not-found treatment — no enumeration signal", %{
    conn: conn
  } do
    stranger_org = AccountsFixtures.personal_org!(AccountsFixtures.user!())

    case live(conn, ~p"/organizations/#{stranger_org.slug}") do
      {:ok, view, _html} ->
        assert_redirect(view, ~p"/")

      {:error, {:live_redirect, %{to: to} = redirect}} ->
        assert to == ~p"/"
        assert redirect[:flash]["error"] == "Organization not found."
    end
  end

  # #996: a create in this org reaches an already-open org home. No
  # session held the new row's per-instance topic — the org's
  # collection topic carries the create, the re-read under the actor
  # joins the stream, and the empty state flips. The create rides the
  # same `:create` action POST /api/v1/instances runs, with the org
  # named — the member-fenced org context (#408) — because the
  # fixture's no-argument shape pins to the actor's personal org
  # (SetOrganizationFromActor), and this page renders a real org. The
  # grant funds the create's wallet gate; the balance moving $0.00 →
  # $50.00 on the create is the handler's facts refresh (the band
  # never re-reads between mount and the create notification).
  test "an instance created after mount appears without a reload", %{
    conn: conn,
    user: user,
    org: org
  } do
    version = InstanceFixtures.app_version!()

    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")
    assert has_element?(view, "[data-testid='instances-empty']")
    assert has_element?(view, "[data-testid='wallet-balance']", "$0.00")

    # The funded-wallet gate: a member's named-org create needs a
    # positive balance (#124).
    {:ok, wallet} = Billing.ensure_wallet(org)
    {:ok, _grant} = Billing.grant_credits(wallet, 5_000)

    instance =
      Instance.create!(
        %{name: "Created After Mount", app_version_id: version.id, organization_id: org.id},
        actor: user
      )

    # No remount: the broadcast re-streams the row, count + empty state
    # follow, and the band's balance moves with the facts refresh.
    assert has_element?(view, "#instances-#{instance.id}", instance.name)
    refute has_element?(view, "[data-testid='instances-empty']")
    assert has_element?(view, "[data-testid='wallet-balance']", "$50.00")
  end

  # Duplicate creates absorb: the known-id guard skips the second
  # per-instance subscribe (Phoenix.PubSub.subscribe is not idempotent
  # — a second one would double-deliver every later broadcast) and the
  # count cannot re-increment past one row.
  test "a duplicate create notification does not double-count", %{
    conn: conn,
    org: org
  } do
    version = InstanceFixtures.app_version!()
    instance = org_instance!(org, version, "Dup Inst")

    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")
    assert has_element?(view, "#instances-#{instance.id}", instance.name)

    # The dashboard suite's hand-built shape — the same notification twice.
    notification = %Ash.Notifier.Notification{
      resource: Instance,
      action: %{name: :create},
      data: %{id: instance.id}
    }

    topic = Events.instance_org_topic(org.id)
    Phoenix.PubSub.broadcast(FluxVale.PubSub, topic, notification)
    Phoenix.PubSub.broadcast(FluxVale.PubSub, topic, notification)

    assert has_element?(view, "#instances-#{instance.id}", instance.name)
    refute has_element?(view, "[data-testid='instances-empty']")

    html = render(view)

    rows =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-testid='instance-row']")

    assert Enum.count(rows) == 1
  end

  # The known-id arm's miss: the row is already streamed when the
  # actor's read of it starts refusing (the membership lapses while
  # the page stays open), and a trailing duplicate create reads back
  # denied — a no-op that keeps the last rendered state (the
  # stale-page posture, never a re-render from the notification).
  test "a duplicate create for a row the actor can no longer read keeps the last state", %{
    conn: conn,
    org: org,
    user: user
  } do
    version = InstanceFixtures.app_version!()
    instance = org_instance!(org, version, "Lapse Inst")
    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")
    assert has_element?(view, "#instances-#{instance.id}", instance.name)

    # Test precondition (mirroring seeds): the membership lapses while
    # the page stays open, so the re-read under the actor denies.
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

    assert has_element?(view, "#instances-#{instance.id}", instance.name)
  end

  # The tenant boundary's forged-delivery arm: a create notification
  # onto this org's topic whose id does not read back under the actor
  # (a foreign or forged row) is a miss — nothing renders.
  test "a forged create notification for a foreign instance renders nothing", %{
    conn: conn,
    org: org
  } do
    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")
    assert has_element?(view, "[data-testid='instances-empty']")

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

  # The tenant boundary's stale-subscriber arm: the mount-time org
  # topic outlives the membership — the notification still lands, but
  # the re-read under the (now non-member) actor denies, and nothing
  # renders. Degraded to a stale page, never a leaked row. This pin is
  # this page's own proof the create clause renders nothing without an
  # authorized re-read (the dashboard's shape; the arm analysis behind
  # the review round showed this suite's other create tests would pass
  # even if the re-read lost its actor).
  test "a create after the actor's membership was removed renders nothing", %{
    conn: conn,
    org: org,
    user: user
  } do
    version = InstanceFixtures.app_version!()

    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")
    assert has_element?(view, "[data-testid='instances-empty']")

    # Test precondition (mirroring seeds): drop the viewing member's
    # membership outside authorization so the membership row is gone
    # while the mounted session keeps its org-topic subscription.
    [membership] =
      Membership
      |> Ash.Query.filter(user_id == ^user.id and organization_id == ^org.id)
      |> Ash.read!(authorize?: false)

    Membership.destroy!(membership, authorize?: false)

    # The create runs as a second user past authorization — the point
    # is the broadcast on the still-subscribed org topic, not who wrote
    # it (the named-org create, the created-after-mount test's shape).
    other = SessionHelpers.user!()

    Instance.create!(
      %{name: "After Removal", app_version_id: version.id, organization_id: org.id},
      actor: other,
      authorize?: false
    )

    # The page keeps its last rendered state: no new row, count and
    # empty state unchanged.
    refute has_element?(view, "[data-testid='instance-row']")
    assert has_element?(view, "[data-testid='instances-empty']")
  end

  # The tenant boundary's forged-cross-org arm: the notification rides
  # THIS org's topic but names a real row of the actor's OTHER org —
  # the actor's own read authorizes it, so the org-id pin is what
  # routes it to the miss path (the unknown arm unwinds its
  # subscription; nothing renders).
  test "a forged cross-org create naming a real row of another org renders nothing", %{
    conn: conn,
    user: user,
    org: org
  } do
    version = InstanceFixtures.app_version!()

    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")
    assert has_element?(view, "[data-testid='instances-empty']")

    other = team_org!(user)
    foreign = org_instance!(other, version, "Cross Org Inst")

    notification = %Ash.Notifier.Notification{
      resource: Instance,
      action: %{name: :create},
      data: %{id: foreign.id}
    }

    Phoenix.PubSub.broadcast(
      FluxVale.PubSub,
      Events.instance_org_topic(org.id),
      notification
    )

    refute has_element?(view, "[data-testid='instance-row']")
    assert has_element?(view, "[data-testid='instances-empty']")
  end

  # The known arm's org-id pin: the row was THIS org's at mount (its id
  # is in the known set), then re-parented to the actor's other org
  # mid-session — a trailing duplicate create reads it back authorized
  # but foreign. A plain no-op: the last rendered state stands (the
  # stale-page posture), never a re-render of a row this page no
  # longer owns.
  test "a duplicate create for a row re-parented to another org is a no-op", %{
    conn: conn,
    user: user,
    org: org
  } do
    version = InstanceFixtures.app_version!()
    instance = org_instance!(org, version, "Reparented Inst")

    {:ok, view, _html} = live(conn, ~p"/organizations/#{org.slug}")
    assert has_element?(view, "#instances-#{instance.id}", instance.name)

    # Test precondition (mirroring seeds): no update action re-parents
    # a row, so the move rides Repo.update_all — the action-bypass the
    # seed suite's plant shape sanctions.
    other = team_org!(user)

    re_parent =
      from(i in Instance,
        where: i.id == ^instance.id,
        update: [set: [organization_id: ^other.id]]
      )

    {1, _result} = FluxVale.Repo.update_all(re_parent, [])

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

    # The no-op: the row keeps its last rendered slot; still one row,
    # no count move.
    assert has_element?(view, "#instances-#{instance.id}", instance.name)

    html = render(view)

    rows =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-testid='instance-row']")

    assert Enum.count(rows) == 1
  end

  # A second org with a non-owner member: both creates are system-only
  # (#119 — the create policies forbid actor-driven rows), so the
  # preconditions ride the actions with authorize?: false, mirroring
  # seeds. The :member row is the sanctioned precondition for the
  # role-distinction assertions (nothing in the system makes one yet).
  defp team_org!(member) do
    owner = AccountsFixtures.user!()

    org =
      Organization.create!(
        %{
          name: "Team Org #{System.unique_integer([:positive])}",
          slug: "team-#{System.unique_integer([:positive])}"
        },
        authorize?: false
      )

    Membership.create!(%{organization_id: org.id, user_id: owner.id, role: :owner},
      authorize?: false
    )

    Membership.create!(%{organization_id: org.id, user_id: member.id, role: :member},
      authorize?: false
    )

    org
  end

  # An instance ON a given org. Unnamed creates pin to the actor's
  # personal org (SetOrganizationFromActor's default); a member's
  # named-org create is action-reachable (the #408 member-fenced org
  # context — this file's created-after-mount test rides it). Ash.seed!
  # remains the escape for actorless or non-member preconditions.
  defp org_instance!(org, version, name, status \\ :pending) do
    Ash.Seed.seed!(Instance, %{
      name: "#{name} #{System.unique_integer([:positive])}",
      slug: "inst-#{System.unique_integer([:positive])}",
      image: "registry.example.com/org:1",
      port: 3000,
      healthcheck_path: "/",
      status: status,
      namespace: "fluxvale-app-org-#{System.unique_integer([:positive])}",
      deployed_at: DateTime.utc_now(),
      env_vars: %{},
      app_version_id: version.id,
      organization_id: org.id
    })
  end
end
