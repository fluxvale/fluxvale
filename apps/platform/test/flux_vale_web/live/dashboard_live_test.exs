defmodule FluxValeWeb.DashboardLiveTest do
  @moduledoc false

  # The signed-in root (#205): balance + runway metric cards, the
  # instances overview with live status, fresh-account empty states,
  # and the broadcast-driven re-stream. Mounted through live_render —
  # the same entry PageController uses for `/`.

  use FluxValeWeb.ConnCase, async: true
  use Mimic

  import Phoenix.LiveViewTest

  alias FluxVale.Accounts
  alias FluxVale.Accounts.Membership
  alias FluxVale.Billing
  alias FluxVale.Clients.K8s
  alias FluxVale.Clients.K8s.Resources.Deployment
  alias FluxVale.Clients.K8s.Resources.Ingress
  alias FluxVale.Clients.K8s.Resources.Middleware
  alias FluxVale.Clients.K8s.Resources.Namespace
  alias FluxVale.Clients.K8s.Resources.NetworkPolicy
  alias FluxVale.Clients.K8s.Resources.PersistentVolumeClaim
  alias FluxVale.Clients.K8s.Resources.ResourceQuota
  alias FluxVale.Clients.K8s.Resources.RoleBinding
  alias FluxVale.Clients.K8s.Resources.Secret
  alias FluxVale.Clients.K8s.Resources.Service
  alias FluxVale.Events
  alias FluxVale.Identity.User
  alias FluxVale.Infrastructure.Instance
  alias FluxVale.Infrastructure.Operations.InstanceK8s
  alias FluxVale.TestSupport.AccountsFixtures
  alias FluxVale.TestSupport.InstanceFixtures
  alias FluxVale.TestSupport.SessionHelpers

  require Ash.Query

  # Micro-cents per cent — Billing's debit/credit unit (the wallet
  # shape tests below trade in it).
  @micro_per_cent 10_000

  # The instance route suite's stub set — the deploy trigger's inline
  # run applies the whole namespace (test/flux_vale_web/api/
  # instance_route_test.exs stub_k8s/0, the MCP-sequence test below).
  defp stub_k8s do
    stub(K8s, :kubeconfig, fn nil -> {:ok, %{}} end)

    stub(Namespace, :create, fn _kc, _ns, _spec -> {:ok, %{}} end)
    stub(RoleBinding, :create, fn _kc, _ns, _n, _spec -> {:ok, %{}} end)
    stub(ResourceQuota, :create, fn _kc, _ns, _n, _spec -> {:ok, %{}} end)
    stub(NetworkPolicy, :create, fn _kc, _ns, _n, _spec -> {:ok, %{}} end)
    stub(PersistentVolumeClaim, :create, fn _kc, _ns, _n, _spec -> {:ok, %{}} end)
    stub(Secret, :create, fn _kc, _ns, _n, _data -> {:ok, %{}} end)
    stub(Deployment, :create, fn _kc, _ns, _n, _spec -> {:ok, %{}} end)
    stub(Service, :create, fn _kc, _ns, _n, _spec -> {:ok, %{}} end)
    stub(Ingress, :create, fn _kc, _ns, _n, _spec -> {:ok, %{}} end)
    stub(Middleware, :create, fn _kc, _ns, _name, _spec -> {:ok, %{}} end)
    stub(Deployment, :scale, fn _kc, _ns, _n, _r -> {:ok, %{}} end)
  end

  setup %{conn: conn} do
    {user, conn} = SessionHelpers.user_with_session(conn)
    version = InstanceFixtures.app_version!()
    InstanceFixtures.local_cluster!()
    %{user: user, conn: conn, version: version}
  end

  # The controller's exact entry: GET / — the session-aware root
  # resolves the actor, live_renders this view, and LiveViewTest's
  # proxy adopts the rendered child.
  defp dashboard(conn), do: live(conn, ~p"/")

  test "a fresh account gets the empty state, welcome hint, and quick actions", %{
    conn: conn
  } do
    {:ok, view, html} = dashboard(conn)

    assert has_element?(view, "h1", "Dashboard")
    assert has_element?(view, "[data-testid='dashboard-balance']")
    # No instances → no burn → the infinite-runway shape.
    assert has_element?(view, "[data-testid='dashboard-runway']", "No active burn")

    assert has_element?(
             view,
             "[data-testid='dashboard-runway']",
             "Your first deploy starts the meter."
           )

    assert html =~ "No instances yet"

    # #817: the empty state's handoff affordance is a button now — it
    # opens the onboarding modal instead of navigating.
    assert has_element?(view, "[data-testid='dashboard-agent-button']")

    assert html =~ "Welcome credit ready"
    assert html =~ "in your wallet. Your first deploy is on us."
    # Quick actions (#205): deploy from catalog, top up.
    assert has_element?(view, "a[href='/apps']", "Deploy an app")
    assert has_element?(view, "a[href='/billing/topup']", "Top up wallet")
    assert has_element?(view, "a[href='/instances']", "View all")
  end

  # #817: the button opens the same AgentPanel body /agent renders,
  # computed at open from the personal org — and omits the dismissal,
  # which stays the page's tail.
  test "the fresh-account agent button opens the onboarding modal", %{
    conn: conn,
    user: user
  } do
    org = AccountsFixtures.personal_org!(user)

    {:ok, view, _html} = dashboard(conn)

    view
    |> element("[data-testid='dashboard-agent-button']")
    |> render_click()

    assert has_element?(view, "[data-testid='agent-modal']")

    assert has_element?(
             view,
             "[data-testid='agent-modal'] [data-testid='agent-prompt']",
             org.name
           )

    assert has_element?(
             view,
             "[data-testid='agent-modal'] [data-testid='agent-prompt']",
             org.slug
           )

    assert has_element?(
             view,
             "[data-testid='agent-modal'] [data-testid='agent-what-it-will-do']"
           )

    # The full-page link rides the footer…
    assert has_element?(view, "[data-testid='agent-modal-panel-link'][href='/agent']")

    # …and the dismissal card is /agent's, never the modal's.
    refute has_element?(view, "[data-testid='agent-modal'] [data-testid='agent-dismiss']")
  end

  test "the onboarding modal closes on the close button, Escape, and a backdrop click", %{
    conn: conn
  } do
    {:ok, view, _html} = dashboard(conn)

    # The close button…
    view
    |> element("[data-testid='dashboard-agent-button']")
    |> render_click()

    assert has_element?(view, "[data-testid='agent-modal']")

    view
    |> element("[data-testid='agent-modal-close']")
    |> render_click()

    refute has_element?(view, "[data-testid='agent-modal']")

    # …Escape — native to the <dialog> now: the browser closes it and the
    # colocated hook pushes close-agent-modal from the dialog's close
    # event. LiveViewTest can't drive a browser, so render that same
    # server event directly…
    view
    |> element("[data-testid='dashboard-agent-button']")
    |> render_click()

    render_click(view, "close-agent-modal")

    refute has_element?(view, "[data-testid='agent-modal']")

    # …and a backdrop click closes — the ONLY click surface that does.
    # The panel-click arm is structural, not behavioral: LiveViewTest
    # dispatches only bound events, so an unbound panel body can't be
    # clicked server-side. The pin is the binding map itself — phx-click
    # on the backdrop (and the close button, proven above) and NONE on
    # the root or the panel, so no click inside the panel can reach a
    # dismissal. A refactor hoisting phx-click onto either level turns
    # these refutes red instead of silently dismissing on every panel
    # click.
    view
    |> element("[data-testid='dashboard-agent-button']")
    |> render_click()

    assert has_element?(view, "[data-testid='agent-modal']")
    assert has_element?(view, "[data-testid='agent-modal-backdrop'][phx-click]")
    refute has_element?(view, "[data-testid='agent-modal'][phx-click]")
    refute has_element?(view, "[data-testid='agent-modal-panel'][phx-click]")

    view
    |> element("[data-testid='agent-modal-backdrop']")
    |> render_click()

    refute has_element?(view, "[data-testid='agent-modal']")
  end

  # D3: the button exists exactly while the empty state does — one
  # instance and both the button and the modal are gone.
  test "a deployed account shows neither the agent button nor the modal", %{
    conn: conn,
    user: user,
    version: version
  } do
    instance = InstanceFixtures.instance!(version, user)
    InstanceFixtures.walk_to!(instance, :running)

    {:ok, view, _html} = dashboard(conn)

    refute has_element?(view, "[data-testid='dashboard-agent-button']")
    refute has_element?(view, "[data-testid='agent-modal']")
  end

  test "lists the actor's instances — quiet on running, friendly copy on noisy", %{
    conn: conn,
    user: user,
    version: version
  } do
    mine = InstanceFixtures.instance!(version, user)
    running = InstanceFixtures.walk_to!(mine, :running)

    deploying = InstanceFixtures.instance!(version, user)
    InstanceFixtures.walk_to!(deploying, :deploying)

    theirs = SessionHelpers.user!()
    their_row = InstanceFixtures.instance!(version, theirs)

    {:ok, view, html} = dashboard(conn)

    assert has_element?(view, "#instances-#{running.id}", running.name)
    # Running is quiet (badge only)…
    refute html =~ "Your app is up and running."
    # …a deploying row earns its copy.
    assert has_element?(view, "#instances-#{deploying.id}", "Provisioning")
    assert has_element?(view, "[data-testid='instance-status-message']", "Setting up your app.")
    # Owner-scoped: the other actor's row never appears.
    refute has_element?(view, "#instances-#{their_row.id}")
  end

  # #179 quiet-on-settled, T7 alignment: sleeping is a settled state —
  # the badge says enough, the asleep paragraph stays on the show page.
  # (The list rows were always quiet here; the dashboard matched them.)
  test "a sleeping instance is quiet on the dashboard — badge only", %{
    conn: conn,
    user: user,
    version: version
  } do
    instance = InstanceFixtures.instance!(version, user)
    InstanceFixtures.walk_to!(instance, :sleeping)

    {:ok, view, html} = dashboard(conn)

    assert has_element?(view, "#instances-#{instance.id}", "Sleeping")
    refute html =~ "wakes automatically"
    refute has_element?(view, "#instances-#{instance.id} [data-testid='instance-status-message']")
  end

  test "a running priced instance burns — finite runway with the burn hint", %{
    conn: conn,
    user: user,
    version: version
  } do
    instance = InstanceFixtures.instance!(version, user)
    InstanceFixtures.walk_to!(instance, :running)

    {:ok, view, _html} = dashboard(conn)

    # Welcome balance $3 at the fixture's $1/mo size → ≈ 3 months.
    assert has_element?(view, "[data-testid='dashboard-runway']", "≈ 3 months")

    assert has_element?(
             view,
             "[data-testid='dashboard-runway']",
             ~r/at \$[\d.]+\/mo current burn/
           )

    # Exact cents: the hint must ROUND the reconstructed rate, not
    # truncate it again — ComputeRunway's µ¢/h conversion already
    # floors, and a second floor displayed $1.00/mo as "$0.99/mo"
    # (CodeRabbit #351; the billing surface's own test is the
    # reference). S11 pins the dashboard twin to the same cents.
    assert has_element?(view, "[data-testid='dashboard-runway']", "at $1.00/mo current burn")
  end

  # Zero burn isn't always a fresh account: a pending row accrues
  # nothing, and the hint must not promise a "first deploy".
  test "zero burn with instances reads neutral, not onboarding", %{
    conn: conn,
    user: user,
    version: version
  } do
    InstanceFixtures.instance!(version, user)

    {:ok, view, _html} = dashboard(conn)

    assert has_element?(view, "[data-testid='dashboard-runway']", "No active burn")
    assert has_element?(view, "[data-testid='dashboard-runway']", "Nothing burning right now.")
    refute render(view) =~ "Your first deploy starts the meter."
  end

  # The formatter's remaining arms, one wallet shape each (the month
  # arm is the test above): singular hour, under-an-hour, days,
  # depleted. Each shape owns its user so the arithmetic stays flat.
  test "runway copy tracks the balance-to-burn shape" do
    check = fn monthly_cents, cents_left, expected_runway, expected_balance ->
      {user, conn} = SessionHelpers.user_with_session(Phoenix.ConnTest.build_conn())

      org = AccountsFixtures.personal_org!(user)
      {:ok, wallet} = Billing.ensure_wallet(org)

      # Deploy first (creates are balance-gated), then shape the wallet.
      version = InstanceFixtures.app_version!(monthly_cents: monthly_cents)
      instance = InstanceFixtures.instance!(version, user)
      InstanceFixtures.walk_to!(instance, :running)

      {:ok, balance} = Billing.balance(wallet, actor: user)
      Billing.debit_wallet(wallet, (balance - cents_left) * @micro_per_cent)

      {:ok, view, _html} = dashboard(conn)

      assert has_element?(view, "[data-testid='dashboard-runway']", expected_runway)

      if expected_balance do
        assert has_element?(view, "[data-testid='dashboard-balance']", expected_balance)
      end
    end

    check.(1000, 2, "≈ 1 hour", nil)
    check.(1000, 1, "under an hour", nil)
    check.(100, 100, "≈ 30 days", nil)

    # The wallet crossed zero — no "under an hour" sugar on a spent
    # balance, and the balance card carries the minus sign.
    check.(100, -4, "Depleted", "-$0.04")
  end

  test "a status broadcast re-streams the row in place", %{
    conn: conn,
    user: user,
    version: version
  } do
    instance = InstanceFixtures.instance!(version, user)
    deployed = InstanceFixtures.walk_to!(instance, :deploying)

    {:ok, view, _html} = dashboard(conn)

    assert has_element?(view, "#instances-#{deployed.id}", "Provisioning")

    InstanceK8s.update_status(deployed, :starting, nil)

    assert has_element?(view, "#instances-#{deployed.id}", "Starting")
  end

  # CodeRabbit #207: a transition that changes burn must move the
  # runway card with the row — a live "Running" badge under a stale
  # "No active burn" contradicts the dashboard's own live status.
  test "a burn-starting broadcast refreshes the runway card", %{
    conn: conn,
    user: user,
    version: version
  } do
    instance = InstanceFixtures.instance!(version, user)
    deployed = InstanceFixtures.walk_to!(instance, :deploying)

    {:ok, view, _html} = dashboard(conn)

    assert has_element?(view, "[data-testid='dashboard-runway']", "No active burn")

    {:ok, starting} = InstanceK8s.update_status(deployed, :starting, nil)
    InstanceK8s.update_status(starting, :running, nil)

    assert has_element?(view, "#instances-#{instance.id}", "Running")

    assert has_element?(
             view,
             "[data-testid='dashboard-runway']",
             ~r/at \$[\d.]+\/mo current burn/
           )
  end

  # #996 slice 4: the wallet card is live — a posting landing after
  # mount (the webhook's own surface, another tab, the sweep) re-reads
  # the runway projection without a reload.
  test "a posting after mount moves the wallet card without a reload", %{
    conn: conn,
    user: user
  } do
    {:ok, org} = Accounts.personal_org_for_user(user.id, authorize?: false)
    {:ok, wallet} = Billing.ensure_wallet(org)

    # Pin the start at exactly zero (the billing page's setup posture —
    # the signup grants vary; the tests below own their arithmetic).
    {:ok, balance} = Billing.balance(wallet, authorize?: false)
    {:ok, _drain} = Billing.debit_wallet(wallet, balance * @micro_per_cent)

    {:ok, view, _html} = dashboard(conn)
    assert has_element?(view, "[data-testid='dashboard-balance']", "$0.00")

    {:ok, _entry} = Billing.credit_wallet(wallet, 5_000)

    assert has_element?(view, "[data-testid='dashboard-balance']", "$50.00")
  end

  test "a destroy broadcast drops the row and the count follows", %{
    conn: conn,
    user: user,
    version: version
  } do
    instance = InstanceFixtures.instance!(version, user)
    InstanceFixtures.walk_to!(instance, :running)

    {:ok, view, _html} = dashboard(conn)

    Instance.delete(instance.id, actor: user)

    html = render(view)

    refute has_element?(view, "#instances-#{instance.id}")
    assert html =~ "No instances yet"
  end

  # #996 slice 1's headline: the create the API route runs reaches an
  # already-open dashboard. No session held the new row's per-instance
  # topic — the org's collection topic carries the create, the re-read
  # under the actor joins the stream, and the empty state flips.
  test "an instance created after mount appears without a reload", %{
    conn: conn,
    user: user,
    version: version
  } do
    {:ok, view, html} = dashboard(conn)
    assert html =~ "No instances yet"

    # The exact action POST /api/v1/instances runs.
    instance = InstanceFixtures.instance!(version, user)

    # No remount: the broadcast re-streams the row, the count follows.
    assert has_element?(view, "#instances-#{instance.id}", instance.name)
    refute render(view) =~ "No instances yet"
  end

  # The MCP deploy sequence end to end (POST /instances, then PATCH
  # …/deploy — what apps/mcp/src/upstream.rs drives): the row appears
  # on the org topic, and its badge re-renders as the deploy's
  # broadcasts land on the per-instance topic the create clause took.
  test "the MCP deploy sequence lands the row and moves its badge live", %{
    conn: conn,
    user: user,
    version: version
  } do
    stub_k8s()

    {:ok, view, html} = dashboard(conn)
    assert html =~ "No instances yet"

    instance = InstanceFixtures.instance!(version, user)
    assert has_element?(view, "#instances-#{instance.id}", instance.name)

    # The inline trigger rides within this call; the :starting write is
    # the last broadcast in the view's mailbox when it returns.
    {:ok, _deploying} = Instance.deploy(instance, actor: user)

    assert has_element?(view, "#instances-#{instance.id}", "Starting")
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
    {:ok, view, _html} = dashboard(conn)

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

  # CodeRabbit round: the create notification may trail the row's own
  # transitions (mailbox backlog). The view was never subscribed to the
  # row's per-instance topic when :running landed, so the create
  # handler's re-read is the only place the runway card can catch up —
  # its wallet refresh moves the burn with the row.
  test "a delayed create notification still refreshes the wallet", %{
    conn: conn,
    user: user,
    version: version
  } do
    {:ok, view, html} = dashboard(conn)
    assert html =~ "No instances yet"

    instance = InstanceFixtures.instance!(version, user)
    InstanceFixtures.walk_to!(instance, :running)

    # No view interaction between the writes: the org-topic create is
    # the only notification this view ever received for the row.
    assert has_element?(view, "#instances-#{instance.id}", "Running")

    assert has_element?(
             view,
             "[data-testid='dashboard-runway']",
             ~r/at \$[\d.]+\/mo current burn/
           )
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
    {:ok, view, _html} = dashboard(conn)

    instance = InstanceFixtures.instance!(version, user)
    assert has_element?(view, "#instances-#{instance.id}", instance.name)

    {:ok, org} = Accounts.personal_org_for_user(user.id, authorize?: false)

    # The show_test.exs hand-built shape — the same notification twice.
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
    refute html =~ "No instances yet"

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
    assert render(view) =~ "No instances yet"
  end

  # The known-id arm's miss: the row is already streamed when the
  # actor's read of it starts refusing (the membership lapses while the
  # page stays open), and a trailing duplicate create reads back
  # denied — a no-op that keeps the last rendered state (the
  # stale-page posture, never a re-render from the notification).
  test "a duplicate create for a row the actor can no longer read keeps the last state", %{
    conn: conn,
    user: user,
    version: version
  } do
    instance = InstanceFixtures.instance!(version, user)
    {:ok, view, html} = dashboard(conn)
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
    {:ok, view, _html} = dashboard(conn)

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

    html = render(view)
    refute has_element?(view, "[data-testid='instance-row']")
    assert html =~ "No instances yet"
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
    {:ok, view, _html} = dashboard(conn)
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

    html = render(view)
    refute has_element?(view, "[data-testid='instance-row']")
    assert html =~ "No instances yet"
  end

  test "a stale notification for a torn-down row must not crash", %{
    conn: conn,
    user: user,
    version: version
  } do
    instance = InstanceFixtures.instance!(version, user)
    InstanceFixtures.walk_to!(instance, :running)

    {:ok, view, _html} = dashboard(conn)

    # The exact interleaving the re-read exists for: an update_status
    # notification for a row teardown already deleted.
    Instance.delete(instance.id, actor: user)

    notification = %Ash.Notifier.Notification{
      resource: Instance,
      action: %{name: :update_status},
      data: instance
    }

    Phoenix.PubSub.broadcast(FluxVale.PubSub, "instances:#{instance.id}", notification)

    refute has_element?(view, "#instances-#{instance.id}")
  end

  test "a user without an org keeps the dashboard — billing callout, no metric cards", %{
    conn: conn
  } do
    # Ash.seed! — the only way to produce an org-less user: the create
    # action's JIT change always provisions one (state actions can't
    # produce, the documented seed! exception). attach_primary_email!
    # gives the row the create path would have (#287: the users table
    # carries no address; #285 T3 resolves identity through the table).
    n = System.unique_integer()
    orgless = Ash.Seed.seed!(User, %{username: "orgless-#{n}"})

    AccountsFixtures.attach_primary_email!(orgless, "orgless-#{n}@fluxvale.test")

    # the #831 gate: a signed-in `/` render models a past-onboarding account
    onboarded = SessionHelpers.onboarded!(orgless)
    conn = SessionHelpers.sign_in(conn, onboarded)

    {:ok, view, html} = dashboard(conn)

    assert has_element?(view, "h1", "Dashboard")
    assert html =~ "Billing unavailable"
    refute has_element?(view, "[data-testid='dashboard-balance']")
    # The fresh-account nudge needs the wallet — nothing to promise here.
    refute html =~ "in your wallet. Your first deploy is on us."
  end

  test "a bad session never mounts the dashboard", %{conn: conn} do
    # Through the controller this arm is unreachable (MaybeResolveUser
    # gates first); live_isolated mounts the view alone to prove the
    # on_mount gate still owns the redirect when the session dies
    # between the resolve and the mount.
    conn = Plug.Test.init_test_session(conn, %{"user_token" => "junk"})

    case Phoenix.LiveViewTest.live_isolated(conn, FluxValeWeb.DashboardLive,
           session: %{"user_token" => "junk"}
         ) do
      # Connected-mount arm (a live socket's connect_info carries no
      # request conn): the gate falls back to plain /sign-in.
      {:error, {:live_redirect, %{to: to}}} ->
        assert to == ~p"/sign-in"

      # Static-render arm (#462): the gate's redirect carries the return
      # path (the test conn's request path, "/") — the default landing
      # anyway.
      {:error, {:redirect, %{to: to}}} ->
        assert to == "/sign-in?return_to=%2F"
    end
  end
end
