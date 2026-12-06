defmodule FluxValeWeb.AdminOrgDetailLiveTest do
  @moduledoc false

  # The org detail surface (#501): the wallet summary, the org's
  # instances, and the org's domains (#613), all cross-org under
  # ADR-0047's blanket bypass — the membership probe and its scope
  # note are gone, and the domains card answers for orgs no gateway
  # row stands for. The route gates ride the shared live_session's
  # arms (the anonymous 302 and the non-admin 403, pinned once per
  # surface).

  use FluxValeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias FluxVale.Accounts.Membership
  alias FluxVale.Billing
  alias FluxVale.Events
  alias FluxVale.Identity.User
  alias FluxVale.Infrastructure.AccessDomain
  alias FluxVale.Infrastructure.Instance
  alias FluxVale.Infrastructure.Operations.InstanceK8s
  alias FluxVale.TestSupport.BillingFixtures
  alias FluxVale.TestSupport.InstanceFixtures
  alias FluxVale.TestSupport.SessionHelpers

  require Ash.Query

  @n :erlang.unique_integer([:positive])

  setup %{conn: conn} do
    # ResolveCluster pins THE single cluster row — one per sandbox.
    InstanceFixtures.local_cluster!()

    admin =
      User.create!(
        "admin-orgdetail-admin-#{@n}@fluxvale.com",
        %{platform_role: :admin},
        authorize?: false
      )

    %{admin: admin, conn: SessionHelpers.sign_in(conn, admin), bare_conn: conn}
  end

  # A funded org with the ADMIN as a member, plus the instance
  # fixtures the table renders. The instance create rides the actions
  # with the org's owner as the actor (the funded gate is the create
  # policy's own requirement, so the wallet is funded first).
  defp member_org_with_instances!(admin, status \\ :running) do
    {org, owner} = BillingFixtures.grant_free_org!()
    {:ok, _wallet} = Billing.ensure_wallet(org)
    {:ok, _grant} = Billing.grant_credits(org, 10_000, reason: :adjustment)

    Membership.create!(%{organization_id: org.id, user_id: admin.id, role: :member},
      authorize?: false
    )

    built_version = InstanceFixtures.app_version!()
    version = Ash.load!(built_version, :app)

    instances =
      for _i <- 1..2 do
        built = InstanceFixtures.instance!(version, owner)
        InstanceFixtures.walk_to!(built, status)
      end

    {org, instances, version}
  end

  # The #996 battery's base fixture: a funded org with the admin as a
  # member, plus the owner user the create rides (the create policy's
  # own shape: a member of the named org with a funded wallet). The
  # instances are each test's own.
  defp funded_org!(admin, cents \\ 10_000) do
    {org, owner} = BillingFixtures.grant_free_org!()
    {:ok, _wallet} = Billing.ensure_wallet(org)
    {:ok, _grant} = Billing.grant_credits(org, cents, reason: :adjustment)

    Membership.create!(%{organization_id: org.id, user_id: admin.id, role: :member},
      authorize?: false
    )

    {org, owner}
  end

  defp attribute(view, testid, name) do
    html = render(element(view, "[data-testid='#{testid}']"))
    document = LazyHTML.from_fragment(html)
    matches = LazyHTML.query(document, "[data-testid='#{testid}']")
    first = Enum.at(matches, 0)
    values = LazyHTML.attribute(first, name) || []

    Enum.join(values, "")
  end

  defp text_of(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.trim()
  end

  # The domains card's rendered rows, in DOM order: the name testid
  # carries the row id, the text carries the domain.
  defp domain_rows(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-testid^='admin-orgs-domain-name-']")
    |> Enum.map(fn node ->
      testid =
        node
        |> LazyHTML.attribute("data-testid")
        |> Enum.join("")
        |> String.replace_prefix("admin-orgs-domain-name-", "")

      name =
        node
        |> LazyHTML.text()
        |> String.trim()

      %{id: testid, name: name}
    end)
  end

  # The org's platform domain, system-minted through the system action
  # (the instance-create path's seam), born :verified.
  defp platform_domain!(org) do
    AccessDomain.mint_platform!(
      %{domain: "fluxvale.lvh.me", organization_id: org.id},
      authorize?: false
    )
  end

  # The org's platform row as the instance create minted it — the
  # find-or-create shape, read back for the assertions.
  defp platform_row!(org) do
    AccessDomain
    |> Ash.Query.filter(organization_id == ^org.id and kind == :platform)
    |> Ash.read!(authorize?: false)
    |> Enum.at(0)
  end

  # The custom rows ride Ash.Seed.seed! (the documented exception): the
  # :register action's entitlement gates need a MEMBER actor, and the
  # card's cross-org rendering — not the registration path — is what
  # these tests pin. Non-pending states ride the mark_* funnels (the
  # gateway detail suite's shape).
  defp custom_domain!(org, state) do
    row =
      Ash.Seed.seed!(AccessDomain, %{
        domain: "apps.orgdetail-#{System.unique_integer([:positive])}.com",
        kind: :custom,
        state: :pending,
        organization_id: org.id
      })

    case state do
      :pending ->
        row

      :verified ->
        Ash.update!(row, %{cert_secret_ref: "cert-secret"},
          action: :mark_verified,
          authorize?: false
        )

      :failed ->
        Ash.update!(row, %{}, action: :mark_failed, authorize?: false)

      :needs_attention ->
        verified =
          Ash.update!(row, %{cert_secret_ref: "cert-secret"},
            action: :mark_verified,
            authorize?: false
          )

        Ash.update!(verified, %{}, action: :mark_needs_attention, authorize?: false)
    end
  end

  describe "the instances, inside the read policy" do
    test "a member admin sees the org's instances with the lifecycle grammar", %{
      conn: conn,
      admin: admin
    } do
      {org, [oldest, newest], version} = member_org_with_instances!(admin, :running)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      assert has_element?(view, "[data-testid='admin-orgs-detail']")

      # Newest first: the second create's row precedes the first's —
      # read back as data, in DOM order.
      row_ids =
        view
        |> element("#admin-orgs-instances-table")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-testid^='admin-orgs-instance-']")
        |> Enum.map(fn node ->
          node
          |> LazyHTML.attribute("data-testid")
          |> Enum.join("")
          |> String.replace_prefix("admin-orgs-instance-", "")
        end)

      assert row_ids == [newest.id, oldest.id]

      for instance <- [newest, oldest] do
        assert text_of(view, "[data-testid='admin-orgs-instance-#{instance.id}']") =~
                 instance.name

        # App and version ride the loaded blueprint.
        assert text_of(view, "[data-testid='admin-orgs-app-#{instance.id}']") =~
                 version.app.name

        assert text_of(view, "[data-testid='admin-orgs-app-#{instance.id}']") =~
                 "v#{version.version}"

        # The lifecycle badge grammar, never the raw atom.
        assert text_of(view, "[data-testid='admin-orgs-status-#{instance.id}']") == "Running"

        # The allocation the instance actually runs at, and the full
        # text rides the title for the truncate case.
        allocation = "0.5 CPU · 256 MB · 0 GB"

        assert text_of(view, "[data-testid='admin-orgs-allocation-#{instance.id}']") ==
                 allocation

        assert has_element?(
                 view,
                 "[data-testid='admin-orgs-allocation-#{instance.id}'][title='#{allocation}']"
               )

        created = Calendar.strftime(instance.created_at, "%b %d, %Y")
        assert text_of(view, "[data-testid='admin-orgs-created-#{instance.id}']") == created
      end
    end

    test "the lifecycle strip counts the shown page, and sleep reads honestly", %{
      conn: conn,
      admin: admin
    } do
      {org, [sleeping, _other], _version} = member_org_with_instances!(admin, :sleeping)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      assert text_of(view, "[data-testid='admin-orgs-strip-running']") == "0 running"
      assert text_of(view, "[data-testid='admin-orgs-strip-stopped']") == "0 stopped"
      assert text_of(view, "[data-testid='admin-orgs-strip-sleeping']") == "2 sleeping"

      # The mixed bucket is its own cue: nothing outside the three
      # resting states here.
      assert text_of(view, "[data-testid='admin-orgs-strip-other']") == "0 other"

      # ADR-0036's honest posture: asleep is a resting state the next
      # visitor reverses, at storage-only billing.
      assert has_element?(view, "[data-testid='admin-orgs-sleep-note']")
      assert text_of(view, "[data-testid='admin-orgs-status-#{sleeping.id}']") == "Sleeping"
    end

    test "the strip's other cue names the states the resting rungs omit", %{
      conn: conn,
      admin: admin
    } do
      # One running, one freshly submitted (pending): an "all quiet"
      # reading must not survive a pending-or-errored page.
      {org, owner} = BillingFixtures.grant_free_org!()
      {:ok, _wallet} = Billing.ensure_wallet(org)
      {:ok, _grant} = Billing.grant_credits(org, 10_000, reason: :adjustment)

      Membership.create!(%{organization_id: org.id, user_id: admin.id, role: :member},
        authorize?: false
      )

      version = InstanceFixtures.app_version!()
      built = InstanceFixtures.instance!(version, owner)
      running = InstanceFixtures.walk_to!(built, :running)
      pending = InstanceFixtures.instance!(version, owner)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      assert text_of(view, "[data-testid='admin-orgs-strip-running']") == "1 running"
      assert text_of(view, "[data-testid='admin-orgs-strip-other']") == "1 other"
      assert text_of(view, "[data-testid='admin-orgs-status-#{running.id}']") == "Running"
      assert text_of(view, "[data-testid='admin-orgs-status-#{pending.id}']") == "Submitted"
    end

    test "a status broadcast moves the strip and the row — live truth, not a snapshot", %{
      conn: conn,
      admin: admin
    } do
      {org, [instance, _other], _version} = member_org_with_instances!(admin, :running)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      assert text_of(view, "[data-testid='admin-orgs-strip-running']") == "2 running"

      # The product's own write path broadcasts on instances:<id>; the
      # page follows without a reload.
      {:ok, _stopped} = InstanceK8s.update_status(instance, :stopped, nil)

      assert text_of(view, "[data-testid='admin-orgs-strip-running']") == "1 running"
      assert text_of(view, "[data-testid='admin-orgs-strip-stopped']") == "1 stopped"
      assert text_of(view, "[data-testid='admin-orgs-status-#{instance.id}']") == "Stopped"
    end

    test "a destroy broadcast drops the row and the strip follows", %{conn: conn, admin: admin} do
      {org, [instance, other], _version} = member_org_with_instances!(admin, :running)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      assert text_of(view, "[data-testid='admin-orgs-strip-running']") == "2 running"

      # The never-deployed row hard-deletes synchronously and the
      # :destroy publish rides it.
      Instance.delete(instance.id, actor: admin)

      refute has_element?(view, "[data-testid='admin-orgs-instance-#{instance.id}']")
      assert text_of(view, "[data-testid='admin-orgs-strip-running']") == "1 running"
      assert has_element?(view, "[data-testid='admin-orgs-instance-#{other.id}']")
    end

    test "a destroy that empties the page lands on the empty state", %{conn: conn, admin: admin} do
      # One instance, one broadcast: the strip and the table must not
      # survive as zeroes beside a dangling header.
      {org, owner} = BillingFixtures.grant_free_org!()
      {:ok, _wallet} = Billing.ensure_wallet(org)
      {:ok, _grant} = Billing.grant_credits(org, 10_000, reason: :adjustment)

      Membership.create!(%{organization_id: org.id, user_id: admin.id, role: :member},
        authorize?: false
      )

      version = InstanceFixtures.app_version!()
      instance = InstanceFixtures.instance!(version, owner)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      assert has_element?(view, "[data-testid='admin-orgs-status-strip']")

      Instance.delete(instance.id, actor: admin)

      assert has_element?(view, "[data-testid='admin-orgs-instances-empty']")
      refute has_element?(view, "[data-testid='admin-orgs-status-strip']")
      refute has_element?(view, "[data-testid='admin-orgs-instances-table']")
    end

    test "a stale notification for a torn-down row must not crash", %{conn: conn, admin: admin} do
      # The exact interleaving the re-read exists for: an update_status
      # notification for a row teardown already deleted.
      {org, [instance, _other], _version} = member_org_with_instances!(admin, :running)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      Instance.delete(instance.id, actor: admin)

      notification = %Ash.Notifier.Notification{
        resource: Instance,
        action: %{name: :update_status},
        data: instance
      }

      Phoenix.PubSub.broadcast(FluxVale.PubSub, "instances:#{instance.id}", notification)

      refute has_element?(view, "[data-testid='admin-orgs-instance-#{instance.id}']")
    end

    test "a member admin with zero instances gets the honest empty state", %{
      conn: conn,
      admin: admin
    } do
      {org, _owner} = BillingFixtures.grant_free_org!()
      {:ok, _wallet} = Billing.ensure_wallet(org)
      {:ok, _grant} = Billing.grant_credits(org, 10_000, reason: :adjustment)

      Membership.create!(%{organization_id: org.id, user_id: admin.id, role: :member},
        authorize?: false
      )

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      assert has_element?(view, "[data-testid='admin-orgs-instances-empty']")
      refute has_element?(view, "[data-testid='admin-orgs-status-strip']")

      # The member-scoping regression guard: if the read ever narrows
      # again, the honest scope note's copy returns in place of the
      # empty state — refute the copy, which CAN render, not a testid
      # no template carries anymore.
      refute render(view) =~ "not a member of this org"
      refute render(view) =~ "readable by org members only"
    end

    test "real pagination replaces the old cap: 26 instances make two honest pages", %{
      conn: conn,
      admin: admin
    } do
      {org, owner} = BillingFixtures.grant_free_org!()
      {:ok, _wallet} = Billing.ensure_wallet(org)
      {:ok, _grant} = Billing.grant_credits(org, 10_000, reason: :adjustment)

      Membership.create!(%{organization_id: org.id, user_id: admin.id, role: :member},
        authorize?: false
      )

      version = InstanceFixtures.app_version!()

      instances = for _i <- 1..26, do: InstanceFixtures.instance!(version, owner)
      oldest = List.first(instances)
      newest = List.last(instances)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      # Newest first: a full first page, the oldest instance waiting
      # on page two.
      assert has_element?(
               view,
               "[data-testid='admin-orgs-instances-table-count']",
               "1 to 25 of 26"
             )

      # A column sort swaps the caption honestly: "Newest first" names
      # the default ordering only, the sorted copy names the sort
      # (CodeRabbit, #643). The status/desc pair exercises the
      # remaining label and direction arms (codecov, #643).
      {:ok, sorted_view, _sorted_html} = live(conn, "/admin/orgs/#{org.id}?sort=name&dir=asc")
      sorted_html = render(sorted_view)
      assert sorted_html =~ "Sorted by name"
      refute sorted_html =~ "Newest first"

      {:ok, status_view, _status_html} = live(conn, "/admin/orgs/#{org.id}?sort=status&dir=desc")
      assert render(status_view) =~ "Sorted by status"

      {:ok, created_view, _created_html} =
        live(conn, "/admin/orgs/#{org.id}?sort=created_at&dir=asc")

      assert render(created_view) =~ "Sorted by created date"

      assert has_element?(view, "[data-testid='admin-orgs-instance-#{newest.id}']")
      refute has_element?(view, "[data-testid='admin-orgs-instance-#{oldest.id}']")

      view
      |> element("[data-testid='admin-orgs-instances-table-page-next']")
      |> render_click()

      assert has_element?(view, "[data-testid='admin-orgs-instance-#{oldest.id}']")

      assert has_element?(
               view,
               "[data-testid='admin-orgs-instances-table-page-label']",
               "Page 2 of 2"
             )

      assert_patched(view, "/admin/orgs/#{org.id}?page=2")

      # The table's guard rails: a crafted event is a no-op (the view
      # is unmoved), and a whitelisted sort rides the URL.
      render_click(view, "sort", %{"field" => "not-a-field"})
      render_click(view, "page", %{"nav" => "sideways"})
      render_click(view, "sort", %{})
      render_click(view, "page", %{})
      render_click(view, "size", %{})
      render_click(view, "size", %{"size" => "999"})

      assert has_element?(view, "[data-testid='admin-orgs-instances-table-page-label']")

      {:ok, sorted, _html} = live(conn, "/admin/orgs/#{org.id}?sort=name&dir=asc")

      assert has_element?(sorted, "[data-testid='admin-orgs-instances-table-header-instance']")
    end
  end

  describe "the instances, outside the org" do
    test "a non-member admin sees the org's instances — the blanket widened the read (#644)", %{
      conn: conn
    } do
      # A funded org the admin is deliberately NOT a member of: the
      # bypass admits the read regardless, so the table and the strip
      # render where the scope note used to.
      {org, owner} = BillingFixtures.grant_free_org!()
      {:ok, _wallet} = Billing.ensure_wallet(org)
      {:ok, _grant} = Billing.grant_credits(org, 10_000, reason: :adjustment)

      version = InstanceFixtures.app_version!()
      built = InstanceFixtures.instance!(version, owner)
      instance = InstanceFixtures.walk_to!(built, :running)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      # The positive pin: the foreign org's row renders and the strip
      # counts it — and if member-scoping ever regresses, the scope
      # note's copy comes back in the table's place. The copy refutes
      # are the guard; the old testid no longer exists anywhere.
      assert has_element?(view, "[data-testid='admin-orgs-instance-#{instance.id}']")
      assert has_element?(view, "[data-testid='admin-orgs-status-strip']")
      assert text_of(view, "[data-testid='admin-orgs-strip-running']") == "1 running"
      refute render(view) =~ "not a member of this org"
      refute render(view) =~ "readable by org members only"
    end
  end

  describe "the live creates (#996)" do
    test "an instance created in the viewed org joins the table and the strip", %{
      conn: conn,
      admin: admin
    } do
      {org, owner} = funded_org!(admin)
      version = InstanceFixtures.app_version!()
      built = InstanceFixtures.instance!(version, owner)
      seeded = InstanceFixtures.walk_to!(built, :running)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      assert has_element?(view, "[data-testid='admin-orgs-instance-#{seeded.id}']")
      assert text_of(view, "[data-testid='admin-orgs-strip-running']") == "1 running"

      # The member's own create path — the exact action the panel
      # wizard and the JSON:API route run. The broadcast lands on the
      # org's collection topic: no session holds the new row's
      # per-instance topic.
      created =
        Instance.create!(
          %{name: "Created After Mount", app_version_id: version.id, organization_id: org.id},
          actor: owner
        )

      # Without a remount: the row renders at the TOP (the list is
      # newest-first) and the strip counts it.
      assert has_element?(
               view,
               "[data-testid='admin-orgs-instance-#{created.id}']",
               "Created After Mount"
             )

      row_ids =
        view
        |> element("#admin-orgs-instances-table")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-testid^='admin-orgs-instance-']")
        |> Enum.map(fn node ->
          node
          |> LazyHTML.attribute("data-testid")
          |> Enum.join("")
          |> String.replace_prefix("admin-orgs-instance-", "")
        end)

      assert row_ids == [created.id, seeded.id]
      assert text_of(view, "[data-testid='admin-orgs-strip-running']") == "1 running"
      assert text_of(view, "[data-testid='admin-orgs-strip-other']") == "1 other"
    end

    test "a duplicate create notification does not double-count", %{
      conn: conn,
      admin: admin
    } do
      {org, owner} = funded_org!(admin)
      version = InstanceFixtures.app_version!()
      instance = InstanceFixtures.instance!(version, owner)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")
      assert has_element?(view, "[data-testid='admin-orgs-instance-#{instance.id}']")

      # The family's hand-built shape — the same notification twice.
      notification = %Ash.Notifier.Notification{
        resource: Instance,
        action: %{name: :create},
        data: %{id: instance.id}
      }

      topic = Events.instance_org_topic(org.id)
      Phoenix.PubSub.broadcast(FluxVale.PubSub, topic, notification)
      Phoenix.PubSub.broadcast(FluxVale.PubSub, topic, notification)

      # The known-id arm: in-place re-streams, never a second
      # subscribe (not idempotent) or a strip move.
      assert text_of(view, "[data-testid='admin-orgs-strip-other']") == "1 other"

      rows =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-testid^='admin-orgs-instance-']")
        |> Enum.count()

      assert rows == 1
    end

    test "a duplicate create for a destroyed row is a no-op", %{
      conn: conn,
      admin: admin
    } do
      {org, owner} = funded_org!(admin)
      version = InstanceFixtures.app_version!()
      instance = InstanceFixtures.instance!(version, owner)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      # Teardown's hard delete drops the row (the destroy clause).
      Instance.delete(instance.id, actor: admin)
      assert has_element?(view, "[data-testid='admin-orgs-instances-empty']")

      # A trailing duplicate create reads back a miss (the row is
      # gone): a no-op, never a resurrection.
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

      refute has_element?(view, "[data-testid='admin-orgs-instance-#{instance.id}']")
      assert has_element?(view, "[data-testid='admin-orgs-instances-empty']")
    end

    test "a forged create notification for a foreign id renders nothing", %{
      conn: conn,
      admin: admin
    } do
      {org, owner} = funded_org!(admin)
      version = InstanceFixtures.app_version!()
      InstanceFixtures.instance!(version, owner)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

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

      # The unknown arm's miss unwinds the subscription it briefly
      # took: nothing renders, the strip stands.
      assert text_of(view, "[data-testid='admin-orgs-strip-other']") == "1 other"

      rows =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-testid^='admin-orgs-instance-']")
        |> Enum.count()

      assert rows == 1
    end

    test "a forged cross-org create naming a real row of another org renders nothing", %{
      conn: conn,
      admin: admin
    } do
      {org, owner} = funded_org!(admin)
      version = InstanceFixtures.app_version!()
      InstanceFixtures.instance!(version, owner)

      # A REAL row of another org: the blanket bypass authorizes the
      # admin's read of it, so only the create clause's org-id pin
      # routes this notification to the miss path.
      {other_org, other_owner} = BillingFixtures.grant_free_org!()
      {:ok, _wallet} = Billing.ensure_wallet(other_org)
      {:ok, _grant} = Billing.grant_credits(other_org, 10_000, reason: :adjustment)

      foreign_version = InstanceFixtures.app_version!()
      foreign = InstanceFixtures.instance!(foreign_version, other_owner)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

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

      refute has_element?(view, "[data-testid='admin-orgs-instance-#{foreign.id}']")
      assert text_of(view, "[data-testid='admin-orgs-strip-other']") == "1 other"

      rows =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-testid^='admin-orgs-instance-']")
        |> Enum.count()

      assert rows == 1
    end

    test "a duplicate create after a status change re-indexes the strip", %{
      conn: conn,
      admin: admin
    } do
      {org, owner} = funded_org!(admin)
      version = InstanceFixtures.app_version!()
      instance = InstanceFixtures.instance!(version, owner)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")
      assert has_element?(view, "[data-testid='admin-orgs-instance-#{instance.id}']")
      assert text_of(view, "[data-testid='admin-orgs-strip-other']") == "1 other"

      # The row walks the funnel after the create landed: pending →
      # running, each step the real update_status broadcast.
      walked = InstanceFixtures.walk_to!(instance, :running)
      assert text_of(view, "[data-testid='admin-orgs-strip-running']") == "1 running"

      # The family's hand-built shape: the trailing duplicate create.
      notification = %Ash.Notifier.Notification{
        resource: Instance,
        action: %{name: :create},
        data: %{id: walked.id}
      }

      Phoenix.PubSub.broadcast(
        FluxVale.PubSub,
        Events.instance_org_topic(org.id),
        notification
      )

      # The known arm re-streams the row at its CURRENT status — the
      # strip must move with it: the new status keeps the row, the old
      # status's count drops it.
      assert text_of(view, "[data-testid='admin-orgs-strip-running']") == "1 running"
      assert text_of(view, "[data-testid='admin-orgs-strip-other']") == "0 other"

      rows =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-testid^='admin-orgs-instance-']")
        |> Enum.count()

      assert rows == 1
    end

    test "a forged cross-org status notification naming a real foreign row renders nothing", %{
      conn: conn,
      admin: admin
    } do
      {org, owner} = funded_org!(admin)
      version = InstanceFixtures.app_version!()
      InstanceFixtures.instance!(version, owner)

      # A REAL row of another org: the blanket bypass authorizes the
      # admin's read of it, so only the generic handler's org-id pin
      # routes this notification to the miss path.
      {other_org, other_owner} = BillingFixtures.grant_free_org!()
      {:ok, _wallet} = Billing.ensure_wallet(other_org)
      {:ok, _grant} = Billing.grant_credits(other_org, 10_000, reason: :adjustment)

      foreign_version = InstanceFixtures.app_version!()
      foreign = InstanceFixtures.instance!(foreign_version, other_owner)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      # The suite's hand-built status shape, forged onto the org's
      # collection topic — a foreign status notification left queued by
      # the create window's transient subscription rides the same
      # shape (the handler dispatches on data.id).
      notification = %Ash.Notifier.Notification{
        resource: Instance,
        action: %{name: :update_status},
        data: foreign
      }

      Phoenix.PubSub.broadcast(
        FluxVale.PubSub,
        Events.instance_org_topic(org.id),
        notification
      )

      # The generic clause's miss arm: nothing renders, the strip
      # stands, no crash.
      refute has_element?(view, "[data-testid='admin-orgs-instance-#{foreign.id}']")
      assert text_of(view, "[data-testid='admin-orgs-strip-other']") == "1 other"

      rows =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-testid^='admin-orgs-instance-']")
        |> Enum.count()

      assert rows == 1
    end

    test "a live create on the empty page bumps the pager total", %{
      conn: conn,
      admin: admin
    } do
      {org, owner} = funded_org!(admin)
      version = InstanceFixtures.app_version!()

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")
      assert has_element?(view, "[data-testid='admin-orgs-instances-empty']")

      # The member's own create path — the page's live create.
      created =
        Instance.create!(
          %{name: "Counted Create", app_version_id: version.id, organization_id: org.id},
          actor: owner
        )

      assert has_element?(view, "[data-testid='admin-orgs-instance-#{created.id}']")

      # The pager's total is a plain assign — the stream cannot carry
      # a count: the create bumps it beside the insert, or the label
      # keeps the honest zero beside a rendered row.
      assert text_of(view, "[data-testid='admin-orgs-instances-table-count']") ==
               "Showing 1 to 1 of 1."
    end
  end

  describe "the org switch" do
    test "a patch to another org swaps the viewed org and its collection topic", %{
      conn: conn,
      admin: admin
    } do
      {org_a, owner_a} = funded_org!(admin, 10_000)
      {org_b, owner_b} = funded_org!(admin, 20_000)

      version_a = InstanceFixtures.app_version!()
      version_b = InstanceFixtures.app_version!()

      inst_a = InstanceFixtures.instance!(version_a, owner_a)
      inst_b = InstanceFixtures.instance!(version_b, owner_b)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org_a.id}")

      assert has_element?(view, "[data-testid='admin-orgs-instance-#{inst_a.id}']")
      assert text_of(view, "[data-testid='admin-orgs-detail-balance']") == "$100.00"
      assert text_of(view, "[data-testid='admin-orgs-strip-other']") == "1 other"

      # The browser-back shape: both history entries are this
      # LiveView, so the client patches instead of remounting.
      render_patch(view, "/admin/orgs/#{org_b.id}")

      # B's page: B's row and wallet, A's row gone.
      assert has_element?(view, "[data-testid='admin-orgs-instance-#{inst_b.id}']")

      refute has_element?(view, "[data-testid='admin-orgs-instance-#{inst_a.id}']")
      assert text_of(view, "[data-testid='admin-orgs-detail-balance']") == "$200.00"
      assert text_of(view, "[data-testid='admin-orgs-strip-other']") == "1 other"

      # The old org's collection topic left with the switch: a create
      # in A must not land on B's page.
      stale =
        Instance.create!(
          %{name: "Stale Org Create", app_version_id: version_a.id, organization_id: org_a.id},
          actor: owner_a
        )

      refute has_element?(view, "[data-testid='admin-orgs-instance-#{stale.id}']")
      assert text_of(view, "[data-testid='admin-orgs-strip-other']") == "1 other"

      # And B's own topic is live: a create in B joins the table and
      # the strip without a remount.
      created =
        Instance.create!(
          %{name: "New Org Create", app_version_id: version_b.id, organization_id: org_b.id},
          actor: owner_b
        )

      assert has_element?(
               view,
               "[data-testid='admin-orgs-instance-#{created.id}']",
               "New Org Create"
             )

      assert text_of(view, "[data-testid='admin-orgs-strip-other']") == "2 other"
    end

    test "a patch to an unknown org bounces back to the list", %{conn: conn} do
      {org, _owner} = BillingFixtures.grant_free_org!()

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      render_patch(view, "/admin/orgs/00000000-0000-0000-0000-000000000000")

      assert_redirect(view, "/admin/orgs")
    end

    test "a patch with a malformed id takes the same arm", %{conn: conn} do
      {org, _owner} = BillingFixtures.grant_free_org!()

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      render_patch(view, "/admin/orgs/not-a-uuid")

      assert_redirect(view, "/admin/orgs")
    end
  end

  describe "the org's domains (#613)" do
    test "render the platform row and the custom vocabulary, cross-org", %{conn: conn} do
      # A funded org the admin is NOT a member of, with a live instance
      # (the MintDefaultHostname shape: every instance create mints the
      # org's platform domain row) and a registered custom domain —
      # the exact rows the gateway-scoped view could not answer for.
      {org, owner} = BillingFixtures.grant_free_org!()
      {:ok, _wallet} = Billing.ensure_wallet(org)
      {:ok, _grant} = Billing.grant_credits(org, 10_000, reason: :adjustment)

      version = InstanceFixtures.app_version!()
      InstanceFixtures.instance!(version, owner)

      # The instance create already minted the platform row (the
      # MintDefaultHostname find-or-create — the exact shape the card
      # exists to show), so the test reads THAT row back rather than
      # minting a second one.
      platform = platform_row!(org)
      custom = custom_domain!(org, :pending)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      assert has_element?(view, "[data-testid='admin-orgs-detail-domains']")

      assert text_of(view, "[data-testid='admin-orgs-domain-kind-#{platform.id}']") ==
               "Platform"

      assert text_of(view, "[data-testid='admin-orgs-domain-kind-#{custom.id}']") == "Custom"

      assert text_of(view, "[data-testid='admin-orgs-domain-state-#{platform.id}']") ==
               "Verified"

      assert text_of(view, "[data-testid='admin-orgs-domain-state-#{custom.id}']") == "Pending"

      registered = Calendar.strftime(custom.registered_at, "%b %d, %Y")

      assert text_of(view, "[data-testid='admin-orgs-domain-registered-#{custom.id}']") ==
               registered
    end

    test "an org whose only domain is the minted platform row shows exactly that", %{
      conn: conn
    } do
      # The never-enabled-private-access shape: no gateway row exists
      # anywhere, and the platform domain is still the org's to show.
      {org, _owner} = BillingFixtures.grant_free_org!()
      platform = platform_domain!(org)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      assert has_element?(view, "[data-testid='admin-orgs-domain-name-#{platform.id}']")

      assert has_element?(
               view,
               "[data-testid='admin-orgs-detail-domains']",
               "including the platform row every instance create mints"
             )
    end

    test "an org with no domain rows gets the honest empty state", %{conn: conn} do
      {org, _owner} = BillingFixtures.grant_free_org!()

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      assert has_element?(view, "[data-testid='admin-orgs-domains-empty']")
      refute has_element?(view, "[data-testid^='admin-orgs-domain-name-']")
    end

    test "pages the domains card: 25 a page, an honest count, and real controls", %{conn: conn} do
      {org, _owner} = BillingFixtures.grant_free_org!()

      platform = platform_domain!(org)
      for _n <- 1..26, do: custom_domain!(org, :pending)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      # One page of 25 out of the org's 27 rows, counted honestly. The
      # cap and its copy retired with the pager.
      rows = domain_rows(view)
      assert length(rows) == 25

      assert text_of(view, "[data-testid='admin-orgs-domains-count']") ==
               "Showing 1 to 25 of 27."

      assert text_of(view, "[data-testid='admin-orgs-domains-page-label']") == "Page 1 of 2"
      assert has_element?(view, "[data-testid='admin-orgs-domains-page-prev'][disabled]")
      refute has_element?(view, "[data-testid='admin-orgs-domains-page-next'][disabled]")
      refute has_element?(view, "[data-testid='admin-orgs-domains-capped']")

      # Newest registered first: the platform row (minted before the 26
      # customs) is the oldest and rides page two.
      refute Enum.any?(rows, &(&1.id == platform.id))

      view
      |> element("[data-testid='admin-orgs-domains-page-next']")
      |> render_click()

      assert length(domain_rows(view)) == 2

      assert text_of(view, "[data-testid='admin-orgs-domains-count']") ==
               "Showing 26 to 27 of 27."

      assert text_of(view, "[data-testid='admin-orgs-domains-page-label']") == "Page 2 of 2"
      assert has_element?(view, "[data-testid='admin-orgs-domains-page-next'][disabled]")
      refute has_element?(view, "[data-testid='admin-orgs-domains-page-prev'][disabled]")
      assert has_element?(view, "[data-testid='admin-orgs-domain-name-#{platform.id}']")

      # Next past the last page is a guard, not a crash.
      render_click(view, "domains-page", %{"nav" => "next"})
      assert text_of(view, "[data-testid='admin-orgs-domains-page-label']") == "Page 2 of 2"

      view
      |> element("[data-testid='admin-orgs-domains-page-prev']")
      |> render_click()

      assert length(domain_rows(view)) == 25
      assert text_of(view, "[data-testid='admin-orgs-domains-page-label']") == "Page 1 of 2"
    end

    test "a page emptied by a concurrent removal re-clamps instead of claiming no domains", %{
      conn: conn
    } do
      {org, _owner} = BillingFixtures.grant_free_org!()

      platform = platform_domain!(org)
      for _n <- 1..25, do: custom_domain!(org, :pending)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      # 26 rows: page two holds exactly the platform row (the oldest).
      assert text_of(view, "[data-testid='admin-orgs-domains-page-label']") == "Page 1 of 2"

      # Another operator's removal lands between the card's reads. The
      # session state still says two pages, so Next stays offered; the
      # fresh count on the way re-clamps the card to the one page that
      # remains — not the empty state.
      Ash.destroy!(platform, action: :purge, authorize?: false)

      view
      |> element("[data-testid='admin-orgs-domains-page-next']")
      |> render_click()

      assert length(domain_rows(view)) == 25

      assert text_of(view, "[data-testid='admin-orgs-domains-count']") ==
               "Showing 1 to 25 of 25."

      assert text_of(view, "[data-testid='admin-orgs-domains-page-label']") == "Page 1 of 1"
      refute has_element?(view, "[data-testid='admin-orgs-domains-empty']")
    end

    test "the domains size control re-sizes the card and resets the page", %{conn: conn} do
      {org, _owner} = BillingFixtures.grant_free_org!()

      platform_domain!(org)
      for _n <- 1..26, do: custom_domain!(org, :pending)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      view
      |> element("[data-testid='admin-orgs-domains-size-50']")
      |> render_click()

      assert length(domain_rows(view)) == 27

      assert text_of(view, "[data-testid='admin-orgs-domains-count']") ==
               "Showing 1 to 27 of 27."

      assert text_of(view, "[data-testid='admin-orgs-domains-page-label']") == "Page 1 of 1"

      assert has_element?(
               view,
               "[data-testid='admin-orgs-domains-size-50'][aria-pressed=true]"
             )

      assert has_element?(view, "[data-testid='admin-orgs-domains-page-prev'][disabled]")
      assert has_element?(view, "[data-testid='admin-orgs-domains-page-next'][disabled]")
    end

    test "sorts the domains card by its columns, ascending then descending", %{conn: conn} do
      {org, _owner} = BillingFixtures.grant_free_org!()

      platform = platform_domain!(org)
      customs = for _n <- 1..26, do: custom_domain!(org, :pending)
      all = [platform | customs]

      smallest = Enum.min_by(all, & &1.domain).domain
      largest = Enum.max_by(all, & &1.domain).domain

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      # A fresh field sorts ascending; the smallest name leads.
      view
      |> element("[data-testid='admin-orgs-domains-sort-domain']")
      |> render_click()

      assert attribute(view, "admin-orgs-domains-header-domain", "aria-sort") == "ascending"

      [first | _rest] = domain_rows(view)
      assert first.name == smallest

      # The second click flips the same field to descending.
      view
      |> element("[data-testid='admin-orgs-domains-sort-domain']")
      |> render_click()

      assert attribute(view, "admin-orgs-domains-header-domain", "aria-sort") == "descending"

      [descending_first | _rest] = domain_rows(view)
      assert descending_first.name == largest
    end

    test "crafted domain events are no-ops, never crashes", %{conn: conn} do
      {org, _owner} = BillingFixtures.grant_free_org!()

      platform_domain!(org)
      for _n <- 1..3, do: custom_domain!(org, :pending)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      before = domain_rows(view)

      render_click(view, "domains-sort", %{"field" => "nope"})
      render_click(view, "domains-page", %{"nav" => "sideways"})
      render_click(view, "domains-page", %{"nav" => "prev"})
      render_click(view, "domains-size", %{"size" => "999"})
      render_click(view, "domains-sort", %{})
      render_click(view, "domains-page", %{})
      render_click(view, "domains-size", %{})

      assert domain_rows(view) == before
      assert text_of(view, "[data-testid='admin-orgs-domains-page-label']") == "Page 1 of 1"

      assert text_of(view, "[data-testid='admin-orgs-domains-count']") ==
               "Showing 1 to 4 of 4."
    end
  end

  describe "the wallet summary" do
    test "shows the balance, the state badge, the wallet-since stamp, and the detail link", %{
      conn: conn,
      admin: admin
    } do
      {org, _instances, _version} = member_org_with_instances!(admin)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      assert text_of(view, "[data-testid='admin-orgs-detail-balance']") == "$100.00"

      # Positive is the resting rung: plain, no badge at all.
      assert text_of(view, "[data-testid='admin-orgs-detail-state']") == ""

      {:ok, wallet} = Billing.ensure_wallet(org)
      since = Calendar.strftime(wallet.created_at, "%b %d, %Y")
      assert text_of(view, "[data-testid='admin-orgs-detail-wallet-since']") =~ since

      assert has_element?(
               view,
               "[data-testid='admin-orgs-open-wallet'][href='/admin/billing/wallets/#{wallet.id}']"
             )

      assert has_element?(view, "[data-testid='admin-orgs-open-wallet']", "Open wallet")
    end

    test "an org without a wallet says so instead of pretending", %{conn: conn, admin: admin} do
      # A team org that never touched billing: no wallet to read.
      {org, _owner} = BillingFixtures.grant_free_org!()

      Membership.create!(%{organization_id: org.id, user_id: admin.id, role: :member},
        authorize?: false
      )

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      assert has_element?(view, "[data-testid='admin-orgs-detail-no-wallet']")
      refute has_element?(view, "[data-testid='admin-orgs-open-wallet']")
    end
  end

  describe "missing orgs" do
    test "an unknown id bounces back to the list with the flash", %{conn: conn} do
      missing_id = "00000000-0000-0000-0000-000000000000"

      assert {:error, {:live_redirect, %{to: "/admin/orgs", flash: flash}}} =
               live(conn, "/admin/orgs/#{missing_id}")

      assert flash["error"] == "That org does not exist."
    end

    test "a malformed id takes the same arm, flash and all", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/admin/orgs", flash: flash}}} =
               live(conn, "/admin/orgs/not-a-uuid")

      assert flash["error"] == "That org does not exist."
    end
  end

  describe "the instances controls" do
    test "executes every control, and a page-two broadcast never lands in page one",
         %{conn: conn, admin: admin} do
      {org, owner} = BillingFixtures.grant_free_org!()
      {:ok, _wallet} = Billing.ensure_wallet(org)
      {:ok, _grant} = Billing.grant_credits(org, 10_000, reason: :adjustment)

      Membership.create!(%{organization_id: org.id, user_id: admin.id, role: :member},
        authorize?: false
      )

      version = InstanceFixtures.app_version!()

      instances = for _i <- 1..26, do: InstanceFixtures.instance!(version, owner)
      page_two_instance = List.first(instances)

      {:ok, view, _html} = live(conn, "/admin/orgs/#{org.id}")

      # Sort ascending, then the sorted column flips to descending.
      view
      |> element("[data-testid='admin-orgs-instances-table-sort-name']")
      |> render_click()

      assert attribute(view, "admin-orgs-instances-table-header-instance", "aria-sort") ==
               "ascending"

      view
      |> element("[data-testid='admin-orgs-instances-table-sort-name']")
      |> render_click()

      assert attribute(view, "admin-orgs-instances-table-header-instance", "aria-sort") ==
               "descending"

      # Prev: page two, then back to one.
      view
      |> element("[data-testid='admin-orgs-instances-table-page-next']")
      |> render_click()

      assert text_of(view, "[data-testid='admin-orgs-instances-table-page-label']") =~
               "Page 2 of"

      view
      |> element("[data-testid='admin-orgs-instances-table-page-prev']")
      |> render_click()

      # Every size option executes.
      view
      |> element("[data-testid='admin-orgs-instances-table-size-50']")
      |> render_click()

      assert has_element?(
               view,
               "[data-testid='admin-orgs-instances-table-size-50'][aria-pressed=true]"
             )

      view
      |> element("[data-testid='admin-orgs-instances-table-size-100']")
      |> render_click()

      assert has_element?(
               view,
               "[data-testid='admin-orgs-instances-table-size-100'][aria-pressed=true]"
             )

      view
      |> element("[data-testid='admin-orgs-instances-table-size-25']")
      |> render_click()

      assert has_element?(
               view,
               "[data-testid='admin-orgs-instances-table-size-25'][aria-pressed=true]"
             )

      # The deep-link clamp: a crafted page answers with the last one.
      {:ok, clamped, _html} = live(conn, "/admin/orgs/#{org.id}?page=10000")

      assert text_of(clamped, "[data-testid='admin-orgs-instances-table-page-label']") =~
               "Page 2 of 2"

      # The broadcast-leak probe (the reviewer's shape): back on page
      # one, a status broadcast for a PAGE-TWO instance must not land
      # here — the id left the page, its subscription left with it.
      rows_before =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-testid^='admin-orgs-instance-']")
        |> Enum.count()

      Phoenix.PubSub.broadcast(
        FluxVale.PubSub,
        "instances:#{page_two_instance.id}",
        %Ash.Notifier.Notification{data: struct(Instance, id: page_two_instance.id)}
      )

      # Drain the view's mailbox: a sys round-trip is processed after
      # the pending broadcasts (the sanctioned sync, no sleeps).
      _drained = :sys.get_state(view.pid)

      rows_after =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-testid^='admin-orgs-instance-']")
        |> Enum.count()

      assert rows_before == 25
      assert rows_after == 25
    end
  end

  describe "the gates" do
    test "anonymous bounces to /sign-in", %{bare_conn: conn} do
      conn = get(conn, "/admin/orgs/00000000-0000-0000-0000-000000000000")

      assert conn.status == 302
      assert ["/sign-in"] = get_resp_header(conn, "location")
    end

    test "a signed-in non-admin gets a bare 403", %{bare_conn: conn} do
      user = SessionHelpers.user!()
      signed = SessionHelpers.sign_in(conn, user)
      conn = get(signed, "/admin/orgs/00000000-0000-0000-0000-000000000000")

      assert conn.status == 403
    end
  end
end
