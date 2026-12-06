defmodule FluxValeWeb.AdminLive.OrgDetail do
  @moduledoc """
  One org's operator view (#501): the wallet state and the org's
  instances, each rendered exactly as far as its read policy admits.

  Read-only by design (the v1 plan reserved this section's writes).
  The org identity rides the flagged `:admin_lookup` seam (three
  public fields — the wallets lane's read), the wallet rides the read
  policy's platform-admin arm, and the instances and domains ride
  their reads under the blanket platform-admin authority (#644/#648,
  ADR-0047): any admin reads any org's rows, cross-org — the
  membership probe and its scope note are gone with the widened read.

  The instances list is paginated by the shared data table (the
  latest-100 cap retired into real pagination; offset mode). The
  domains card rides the same component as a detail sub-table: its
  view state (sort, page, size) lives in session state, because two
  tables on one page cannot own the same URL params (the moderation
  tags precedent). No writes anywhere on the surface. The page hears
  instance creates live (#996): the viewed org's collection topic is
  subscribed at mount, and an org switch (a patch whose id names
  another org) swaps the topic with the page.
  """

  use FluxValeWeb, :live_view

  alias FluxVale.Accounts.Organization
  alias FluxVale.Billing.Wallet
  alias FluxVale.Events
  alias FluxVale.Infrastructure.AccessDomain
  alias FluxVale.Infrastructure.Instance
  alias FluxValeWeb.AdminComponents
  alias FluxValeWeb.AdminShell
  alias FluxValeWeb.BillingComponents
  alias FluxValeWeb.Components.AdminDataTable

  # The instances table's contract (#501): the sortable fields are
  # the columns the row prints that the instance read carries. The
  # app column is NOT sortable (it rides the app_version relationship),
  # nor the allocation (a computed string). Offset mode (no keyset
  # action on this read).
  @sortable [:name, :status, :created_at]
  @sizes AdminDataTable.default_sizes()

  # The domains table's contract: the card is a detail sub-table, so
  # its view state rides session state — two tables on one page cannot
  # own the same sort/page/size URL params (the moderation tags
  # precedent). Sortable fields are the columns the row prints that the
  # domain read carries.
  @domains_sortable [:domain, :kind, :state, :registered_at]

  @impl Phoenix.LiveView
  def mount(%{"id" => raw_id}, _session, socket) do
    admin = socket.assigns.current_user

    with {:ok, org_id} <- cast_uuid(raw_id),
         {:ok, [org]} <- org_lookup(admin, org_id) do
      # #996: the VIEWED org's collection topic goes up BEFORE the
      # reads (the org home's landed shape) — an instance created in
      # this org reaches the page without a reload. The org id is a
      # path param, so a patch naming another org swaps the topic in
      # handle_params (re_view) — this subscription is never doubled.
      Phoenix.PubSub.subscribe(FluxVale.PubSub, Events.instance_org_topic(org.id))

      wallet = wallet_read(admin, org_id)

      # Live truth (the dashboard's posture, #74): every status-writing
      # action broadcasts on instances:<id>, and the strip and rows
      # follow the broadcasts instead of aging into a lie. The
      # subscriptions ride the loaded page (handle_params); the id set
      # keeps a patch from doubling them. The domains table's view
      # state is session state (see @domains_sortable).
      {:ok,
       socket
       |> assign(
         org: org,
         wallet: wallet,
         subscribed_ids: MapSet.new(),
         domains_table: AdminDataTable.parse_params(%{}, sortable: @domains_sortable)
       )
       |> refresh_domains()}
    else
      # A malformed param (the cast) or a lookup that answers nothing:
      # one arm, one answer — back to the list with the flash.
      _missing ->
        {:ok, missing_org(socket)}
    end
  end

  # The instances table's view state: sort, page, and size ride query
  # params (no search on this read), parsed with garbage-proof
  # fallbacks. The org id is a path param, so a patch whose id names
  # ANOTHER org is the org switch (the browser-back shape: both
  # entries are this LiveView, so the client patches instead of
  # remounting) — re_view re-resolves the org and swaps the collection
  # topic; the same-org patch re-queries only.
  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    state = AdminDataTable.parse_params(params, sortable: @sortable)
    assigned = assign(socket, table: state, columns: columns())
    viewed = socket.assigns.org.id

    case cast_uuid(params["id"]) do
      {:ok, ^viewed} ->
        {:noreply, refresh_instances(assigned)}

      cast ->
        {:noreply, re_view(assigned, cast)}
    end
  end

  # The org switch: the viewed org re-resolves and every card the
  # mount owns re-reads (instances, wallet, domains). The collection
  # topic swaps BEFORE the reads (the mount's shape): the old org's
  # topic releases first — a stale org's creates can never land in
  # the new page's stream — and the new org's topic is up before its
  # instances query, so a create committing inside the read window is
  # still delivered. The row topics ride the per-instance leaving loop
  # in subscribe_to_new: the new page's shown set differs, every old
  # id leaves, each unsubscribes. An unknown or malformed id takes
  # mount's missing arm.
  defp re_view(socket, {:ok, org_id}) do
    admin = socket.assigns.current_user

    case org_lookup(admin, org_id) do
      {:ok, [org]} ->
        Phoenix.PubSub.unsubscribe(
          FluxVale.PubSub,
          Events.instance_org_topic(socket.assigns.org.id)
        )

        Phoenix.PubSub.subscribe(FluxVale.PubSub, Events.instance_org_topic(org.id))

        socket
        |> assign(org: org, wallet: wallet_read(admin, org.id))
        |> refresh_domains()
        |> refresh_instances()

      _missing ->
        missing_org(socket)
    end
  end

  defp re_view(socket, :error), do: missing_org(socket)

  # mount's missing arm, shared with the switch path: one arm, one
  # answer — back to the list with the flash.
  defp missing_org(socket) do
    socket
    |> put_flash(:error, gettext("That org does not exist."))
    |> push_navigate(to: ~p"/admin/orgs")
  end

  # -- events ---------------------------------------------------------------

  # The header sort: whitelisted fields only, click-to-toggle.
  @impl Phoenix.LiveView
  def handle_event("sort", %{"field" => raw_field}, socket) do
    sort = AdminDataTable.toggle_sort(socket.assigns.table.sort, raw_field, @sortable)
    # A crafted field leaves the sort as it was: a true no-op, no
    # page reset, no patch.
    if sort == socket.assigns.table.sort do
      {:noreply, socket}
    else
      push_view(socket, %{socket.assigns.table | sort: sort, page: 1})
    end
  end

  # A crafted field is not a crash: the sort stays as it was.
  def handle_event("sort", _params, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_event("page", %{"nav" => "prev"}, socket) do
    state = %{socket.assigns.table | page: socket.assigns.table.page - 1}

    push_view(socket, state)
  end

  def handle_event("page", %{"nav" => "next"}, socket) do
    state = %{socket.assigns.table | page: socket.assigns.table.page + 1}

    push_view(socket, state)
  end

  # A crafted page event is a no-op.
  def handle_event("page", _params, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_event("size", %{"size" => raw}, socket) do
    size = AdminDataTable.parse_size(raw)
    state = %{socket.assigns.table | size: size, page: 1}

    push_view(socket, state)
  end

  def handle_event("size", _params, socket), do: {:noreply, socket}

  # The domains table's events ride session state (see @domains_sortable):
  # the same toggle-and-reset grammar as the instances table, no URL
  # write. A crafted field leaves the sort as it was: a true no-op.
  def handle_event("domains-sort", %{"field" => raw_field}, socket) do
    state = socket.assigns.domains_table
    sort = AdminDataTable.toggle_sort(state.sort, raw_field, @domains_sortable)
    resorted = %{state | sort: sort, page: 1}

    if sort == state.sort do
      {:noreply, socket}
    else
      {:noreply, refresh_domains(assign(socket, domains_table: resorted))}
    end
  end

  def handle_event("domains-sort", _params, socket), do: {:noreply, socket}

  # The card has no URL round-trip to rescue a bad page, so the handlers
  # guard the window themselves: prev never goes under one, next never
  # past the honest page count.
  def handle_event("domains-page", %{"nav" => "prev"}, socket) do
    state = socket.assigns.domains_table

    if state.page > 1 do
      stepped = %{state | page: state.page - 1}

      {:noreply, refresh_domains(assign(socket, domains_table: stepped))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("domains-page", %{"nav" => "next"}, socket) do
    state = socket.assigns.domains_table
    total_pages = AdminDataTable.page_count(state.total, state.size)

    if state.page < total_pages do
      stepped = %{state | page: state.page + 1}

      {:noreply, refresh_domains(assign(socket, domains_table: stepped))}
    else
      {:noreply, socket}
    end
  end

  # A crafted page event is a no-op.
  def handle_event("domains-page", _params, socket), do: {:noreply, socket}

  def handle_event("domains-size", %{"size" => raw}, socket) do
    state = socket.assigns.domains_table
    size = AdminDataTable.parse_size(raw)

    {:noreply, refresh_domains(assign(socket, domains_table: %{state | size: size, page: 1}))}
  end

  def handle_event("domains-size", _params, socket), do: {:noreply, socket}

  # Every table event is a patch: the URL states the view, and
  # handle_params owns the re-query. replace keeps the browser
  # history clean — a table view is a state, not a navigation.
  defp push_view(socket, state) do
    {:noreply,
     push_patch(
       socket,
       to: AdminDataTable.url_for(~p"/admin/orgs/#{socket.assigns.org.id}", state),
       replace: true
     )}
  end

  # Teardown's hard delete: the row leaves the stream, and the index
  # (and the strip with it) follows.
  @impl Phoenix.LiveView
  def handle_info(
        %Ash.Notifier.Notification{action: %{name: :destroy}, data: %{id: id}},
        socket
      ) do
    socket
    |> stream_delete(:instances, %Instance{id: id})
    |> reindex(Map.delete(socket.assigns.instances_index, id))
    |> then(&{:noreply, &1})
  end

  # #996: a create in the VIEWED org — the org's collection topic is
  # the only way this page hears it (no session holds the new row's
  # per-instance topic). The org-id pin is the scope boundary: the
  # blanket platform-admin bypass authorizes ANY org's row, so
  # authorization alone routes nothing — a forged cross-org
  # notification must land on the miss path, never on this org's page.
  # On a hit the row joins the stream at the TOP (the list is
  # newest-first), the strip re-indexes with it (the page's own
  # reindex/2), and the per-instance subscription taken BEFORE the
  # read keeps every later broadcast flowing for the row. Placed
  # BEFORE the generic clause, which matches any notification with
  # data.id and would swallow it.
  def handle_info(
        %Ash.Notifier.Notification{resource: Instance, action: %{name: :create}} =
          notification,
        socket
      ) do
    id = notification.data.id
    org_id = socket.assigns.org.id

    if MapSet.member?(socket.assigns.subscribed_ids, id) do
      # The known-id arm: the row is already streamed (the mount
      # race's overlap — a create that landed in both the query and
      # the notification, or a trailing duplicate). An in-place
      # re-stream, never a second subscribe (Phoenix.PubSub.subscribe/2
      # is not idempotent) or a strip move.
      case Instance.get_by_id(id, actor: socket.assigns.current_user) do
        {:ok, %{organization_id: ^org_id} = instance} ->
          instance = Ash.load!(instance, [app_version: :app], actor: socket.assigns.current_user)

          # A duplicate can trail a status change: the row re-streams
          # at its current status, so the index (the strip's source)
          # must move with it — without this the strip disagrees with
          # the row until another notification repairs it.
          {:noreply,
           socket
           |> stream_insert(:instances, instance)
           |> reindex(Map.put(socket.assigns.instances_index, id, instance.status))}

        _miss ->
          {:noreply, socket}
      end
    else
      # Subscribe BEFORE the authorized read — read-then-subscribe
      # would silently miss any write that commits between them. A
      # miss (foreign, forged, or already-destroyed id) unwinds the
      # subscription again, leaving nothing behind.
      Phoenix.PubSub.subscribe(FluxVale.PubSub, Events.instance_topic(id))

      case Instance.get_by_id(id, actor: socket.assigns.current_user) do
        {:ok, %{organization_id: ^org_id} = instance} ->
          instance = Ash.load!(instance, [app_version: :app], actor: socket.assigns.current_user)

          ids = MapSet.put(socket.assigns.subscribed_ids, id)

          socket
          |> assign(subscribed_ids: ids)
          # The list is newest-first; a fresh row joins the TOP, and
          # the strip counts the shown page — the index gains the row
          # beside the insert (reindex recomputes the strip and the
          # empty state together).
          |> stream_insert(:instances, instance, at: 0)
          |> reindex(Map.put(socket.assigns.instances_index, id, instance.status))
          # The pager's total is a plain assign (the stream cannot
          # carry a count): bump it beside the insert, or a full page
          # grows a row the pager cannot see — 26 rows rendered, one
          # page reported, Next disabled. No re-window here; the next
          # full re-read re-derives everything.
          |> assign(table: %{socket.assigns.table | total: socket.assigns.table.total + 1})
          |> then(&{:noreply, &1})

        _miss ->
          Phoenix.PubSub.unsubscribe(FluxVale.PubSub, Events.instance_topic(id))
          {:noreply, socket}
      end
    end
  end

  # A status write (the funnel, deploy, a resize): re-read the row on
  # broadcast (the DB is the one ordering that can't lie — a trailing
  # notification can predate fresher writes) and re-stream it loaded,
  # the dashboard's exact posture. The strip re-counts from the index.
  def handle_info(%Ash.Notifier.Notification{data: %{id: id}}, socket) do
    # The org pin: the platform-admin bypass authorizes ANY org's row,
    # so authorization alone routes nothing. A foreign instance's
    # status notification left QUEUED from the create window's
    # transient subscription (the create clause subscribes before its
    # read rejects and unwinds) can land here on this org's collection
    # topic — without the pin the foreign row renders on this org's
    # page. The pin routes it to the miss arm (the member surfaces'
    # re-read-denies shape).
    org_id = socket.assigns.org.id

    case Instance.get_by_id(id, actor: socket.assigns.current_user) do
      {:ok, %{organization_id: ^org_id} = instance} ->
        instance = Ash.load!(instance, [app_version: :app], actor: socket.assigns.current_user)

        socket
        |> stream_insert(:instances, instance)
        |> reindex(Map.put(socket.assigns.instances_index, id, instance.status))
        |> then(&{:noreply, &1})

      _error ->
        # Destroy races land here too: the row left via the destroy
        # clause, nothing to re-read.
        {:noreply, socket}
    end
  end

  # Per-instance subscribe over the loaded page (instance_live/show's
  # pattern), tracking the subscribed ids so a table patch (a new page
  # under the same socket) never doubles a subscription — and the ids
  # that LEFT the page unsubscribe with it, so a stale page's
  # broadcast can never land in the new page's stream. Only the member
  # branch calls this — the hidden state has nothing to follow.
  defp subscribe_to_new(socket, instances) do
    shown = MapSet.new(instances, & &1.id)
    leaving = MapSet.difference(socket.assigns.subscribed_ids, shown)

    Enum.each(leaving, fn id ->
      Phoenix.PubSub.unsubscribe(FluxVale.PubSub, "instances:#{id}")
    end)

    fresh =
      Enum.filter(instances, fn instance ->
        not MapSet.member?(socket.assigns.subscribed_ids, instance.id)
      end)

    Enum.each(fresh, fn instance ->
      Phoenix.PubSub.subscribe(FluxVale.PubSub, "instances:#{instance.id}")
    end)

    assign(socket, subscribed_ids: shown)
  end

  # One index, one recount — and the empty state follows the index:
  # a destroy that empties the page must land on the empty inset, not
  # a zeroed strip beside a header with nothing under it.
  defp reindex(socket, index) do
    assign(socket,
      instances_index: index,
      instances_empty?: index == %{},
      strip: strip_counts(index)
    )
  end

  # A route param is an untyped string: cast before it becomes an
  # argument, so garbage ids take the missing-org arm instead of
  # raising at the action boundary.
  defp cast_uuid(raw_id) do
    case Ecto.UUID.cast(raw_id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> :error
    end
  end

  # The flagged seam (#501): one id in, the switcher's public fields
  # out. An unknown org answers an empty list — the with's match arm.
  defp org_lookup(admin, org_id) do
    Organization
    |> Ash.ActionInput.for_action(:admin_lookup, %{ids: [org_id]}, actor: admin)
    |> Ash.run_action()
  end

  # The wallet read policy's platform-admin arm carries this read (the
  # read! posture: a read failure is the DB-down class). An org can
  # legitimately have no wallet yet — team orgs provision at the first
  # billing touch — and that is an honest :none, not an error.
  defp wallet_read(admin, org_id) do
    case Wallet
         |> Ash.Query.for_read(:get_by_organization, %{organization_id: org_id}, actor: admin)
         |> Ash.Query.load(:balance)
         |> Ash.read!() do
      [wallet] -> {:ok, wallet}
      [] -> :none
    end
  end

  # The instances ride the org-scoped read — but WHO may read them is
  # not answerable from the read alone: the read policy's
  # relates_to_actor_via is a filter check, so a non-member admin's
  # read succeeds with an empty list, indistinguishable from "nothing
  # deployed". The honest scope decision rides the membership probe
  # (the same members-only filter, one row in or none), and only a
  # member admin's read runs. The page rides the shared data table:
  # an honest count, then one server-driven page (offset mode).
  # The blanket authority (#644/#648) widened the instances read
  # cross-org: any platform admin reads any org's instances, so the
  # membership probe and its :hidden arm are gone — the read answers,
  # the page renders. The page rides the shared data table: an honest
  # count, then one server-driven page (offset mode).
  defp refresh_instances(socket) do
    admin = socket.assigns.current_user
    state = socket.assigns.table

    filtered =
      Ash.Query.for_read(
        Instance,
        :list_for_organization,
        %{organization_id: socket.assigns.org.id},
        actor: admin
      )

    total = Ash.count!(filtered)
    page_count = AdminDataTable.page_count(total, state.size)

    # A crafted deep link clamps BEFORE the query is built: the page
    # read runs at the honest offset, never a crafted deep scan.
    page = min(state.page, page_count)

    instances =
      filtered
      |> apply_sort(state.sort)
      |> Ash.Query.load(app_version: :app)
      |> Ash.Query.limit(state.size)
      |> Ash.Query.offset((page - 1) * state.size)
      |> Ash.read!()

    updated = %{state | page: page, total: total}

    # A stream is not enumerable, so the strip's counts ride an
    # id → status index of the SHOWN page (the numbers never read
    # as org totals).
    index = Map.new(instances, fn instance -> {instance.id, instance.status} end)

    socket
    |> subscribe_to_new(instances)
    |> assign(
      table: updated,
      instances_state: :ok,
      instances_empty?: instances == [],
      instances_index: index,
      strip: strip_counts(index)
    )
    |> stream(:instances, instances, reset: true)
  end

  # Newest created first by default; the id tiebreak rides every sort
  # so a same-second page boundary cannot shuffle rows between reads.
  defp apply_sort(query, nil), do: Ash.Query.sort(query, created_at: :desc, id: :desc)

  # Whitelisted atoms only — the param path never builds a sort term.
  defp apply_sort(query, {field, dir}) do
    Ash.Query.sort(query, [{field, dir}, {:id, :desc}])
  end

  # The org's domains (#613's org-scoped read, admitted by the
  # blanket bypass): the same `:list_for_org` the gateway detail
  # rides, here on the org's own page — the platform row every
  # instance create mints renders even for orgs that never enabled
  # private access. Offset mode: one honest count, then one page.
  defp domains_page(admin, org_id, state) do
    filtered =
      Ash.Query.for_read(
        AccessDomain,
        :list_for_org,
        %{organization_id: org_id},
        actor: admin
      )

    # Count first, clamp, then read: a crafted page can never become a
    # deep offset.
    counted = Ash.read!(filtered, page: [limit: 1, offset: 0, count: true])
    total = counted.count || 0
    page_count = AdminDataTable.page_count(total, state.size)
    page = min(state.page, page_count)

    fetched = domains_rows(filtered, state, page)
    {rows, final_page, final_total} = recover_empty_page(filtered, state, fetched, page, total)

    {rows, %{state | page: final_page, total: final_total}}
  end

  defp domains_rows(filtered, state, page) do
    filtered
    |> apply_domains_sort(state.sort)
    |> Ash.read!(page: [limit: state.size, offset: (page - 1) * state.size])
    |> Map.get(:results)
  end

  # The count and the page read are two statements: another writer can
  # remove the last row of a non-first page between them, leaving an
  # empty page while rows remain. Re-count, re-clamp, and read once more
  # rather than claiming the org has no domains.
  defp recover_empty_page(filtered, state, rows, page, total) do
    if rows == [] and page > 1 and total > 0 do
      # coveralls-ignore-start - the count/read interleaving is a race window
      recounted = Ash.read!(filtered, page: [limit: 1, offset: 0, count: true])
      fresh_total = recounted.count || 0
      fresh_page = min(page, AdminDataTable.page_count(fresh_total, state.size))

      {domains_rows(filtered, state, fresh_page), fresh_page, fresh_total}
      # coveralls-ignore-stop
    else
      {rows, page, total}
    end
  end

  # The domains card's re-read: session state in, one server-driven
  # page out, re-streamed under a reset (the instances table's posture).
  # The empty state is the honest zero only: a page emptied by the
  # count/read race keeps its chrome (and Prev) instead of claiming the
  # org registered nothing.
  defp refresh_domains(socket) do
    admin = socket.assigns.current_user
    state = socket.assigns.domains_table
    {rows, updated} = domains_page(admin, socket.assigns.org.id, state)

    socket
    |> assign(domains_table: updated, domains_empty?: rows == [] and updated.total == 0)
    |> stream(:domains, rows, reset: true)
  end

  # Newest registered first by default; the id tiebreak rides every
  # sort so a same-second page boundary cannot shuffle rows between
  # reads.
  defp apply_domains_sort(query, nil) do
    Ash.Query.sort(query, registered_at: :desc, id: :desc)
  end

  # Whitelisted atoms only — the event path never builds a sort term.
  defp apply_domains_sort(query, {field, dir}) do
    Ash.Query.sort(query, [{field, dir}, {:id, :desc}])
  end

  # The strip's counts read the index of the SHOWN page. "other" is
  # the mixed bucket (error, lost, pending, deploying, starting,
  # restoring, deleting) — its own cue, so ten errored instances can
  # never read as "all quiet".
  defp strip_counts(index) do
    statuses = Map.values(index)
    freq = Enum.frequencies(statuses)
    total = map_size(index)

    running = Map.get(freq, :running, 0)
    stopped = Map.get(freq, :stopped, 0)
    sleeping = Map.get(freq, :sleeping, 0)

    %{
      running: running,
      stopped: stopped,
      sleeping: sleeping,
      other: total - running - stopped - sleeping
    }
  end

  # Reached only under the wallet_since guard in the template.
  defp stamp_text(stamp), do: Calendar.strftime(stamp, "%b %d, %Y")

  # The domains card rides the gateway detail's vocabulary (one idiom
  # for the section).
  defp kind_label(:platform), do: gettext("Platform")
  defp kind_label(:custom), do: gettext("Custom")

  # The column declarations, built per render so the labels ride the
  # live locale. Tracks and floors are the shared component's data.
  defp columns do
    [
      %{
        key: :instance,
        label: gettext("Instance"),
        track: "minmax(0,1.2fr)",
        sort: :name,
        floor_rem: 6
      },
      %{key: :app, label: gettext("App"), track: "minmax(0,1fr)", floor_rem: 5},
      %{key: :status, label: gettext("Status"), track: "7.5rem", sort: :status},
      %{key: :allocation, label: gettext("Allocation"), track: "9.5rem"},
      %{
        key: :created,
        label: gettext("Created"),
        track: "6.5rem",
        sort: :created_at
      }
    ]
  end

  # The view state the component renders: the parsed params plus the
  # honest count and the surface's event names.
  # The instances caption: the unsorted list is newest-first; under a
  # column sort the caption names the sort so it cannot contradict the
  # ordering the operator chose (CodeRabbit, #643).
  defp sort_copy(nil) do
    gettext(
      "Newest first. The strip counts the instances on this page only. The instances' own pages live in the product surfaces."
    )
  end

  defp sort_copy({field, dir}) do
    label = sortable_label(field)
    direction = if dir == :asc, do: gettext("ascending"), else: gettext("descending")

    gettext("Sorted by %{label}, %{direction}. The strip counts the instances on this page only.",
      label: label,
      direction: direction
    )
  end

  defp sortable_label(:name), do: gettext("name")
  defp sortable_label(:status), do: gettext("status")
  defp sortable_label(:created_at), do: gettext("created date")

  defp table_meta(state) do
    %{
      query: state.query,
      page: state.page,
      size: state.size,
      sort: state.sort,
      total: state.total,
      sizes: @sizes,
      sort_event: "sort",
      page_event: "page",
      size_event: "size"
    }
  end

  # The domains card's column declarations: the tracks and the floor the
  # row prints, one list the template and the floor math share.
  defp domains_columns do
    [
      %{
        key: :domain,
        label: gettext("Domain"),
        track: "minmax(10rem,1.6fr)",
        sort: :domain,
        floor_rem: 10
      },
      %{key: :kind, label: gettext("Kind"), track: "6.5rem", sort: :kind},
      %{key: :state, label: gettext("State"), track: "10rem", sort: :state},
      %{
        key: :registered,
        label: gettext("Registered"),
        track: "6.5rem",
        sort: :registered_at
      }
    ]
  end

  # The domains table's view state: session state plus the honest count
  # and the card's own event names (see @domains_sortable).
  defp domains_meta(state) do
    %{
      query: state.query,
      page: state.page,
      size: state.size,
      sort: state.sort,
      total: state.total,
      sizes: @sizes,
      sort_event: "domains-sort",
      page_event: "domains-page",
      size_event: "domains-size"
    }
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={@current_user}
      actor_orgs={@actor_orgs}
      personal_org_id={@personal_org_id}
      username={@username}
      nav_section={@nav_section}
      bare
      wide
    >
      <%!-- The console lane (#593): `wide` chrome + `appgram console`
      - flush sidebar, the surface fills the space beside it. --%>
      <div class="appgram console contents" data-testid="admin-orgs-detail">
        <section class="band">
          <div class="wrap pt-8 pb-10">
            <div class="rise">
              <p class="eyebrow">{gettext("Operator console")}</p>
              <h1 class="page-title mt-1.5">{@org.name}</h1>
              <p class="mt-1 font-mono text-sm text-ink-muted">{@org.slug}</p>
              <p class="mt-2 max-w-prose text-base text-ink-muted">
                {gettext(
                  "The org's wallet state and its instances. Instances render only as far as the read policy admits."
                )}
              </p>
              <div class="mt-4">
                <.link
                  navigate={~p"/admin/orgs"}
                  data-testid="admin-orgs-back-link"
                  class="text-sm font-medium text-link underline-offset-2 hover:underline"
                >
                  {gettext("Back to orgs")}
                </.link>
              </div>
            </div>
          </div>
        </section>

        <section class="wrap pt-2 pb-16">
          <div class="rise flex flex-col gap-8 md:flex-row md:gap-12">
            <%!-- The section entry is an ANCESTOR mark (exact: false):
            this page is the orgs section's sub-route, so the sidebar's
            orgs entry carries aria-current="location". --%>
            <AdminShell.sidebar
              current="orgs"
              exact={false}
              pending_requests={@pending_storage_requests}
            />

            <div class="min-w-0 flex-1 space-y-8">
              <%!-- The wallet summary: the state badge and the balance.
              The ledger and its writes live in the wallets section. --%>
              <.card class="space-y-4" data-testid="admin-orgs-detail-wallet-card">
                <div class="flex items-start justify-between gap-4">
                  <div class="min-w-0">
                    <h2 class="text-base font-medium text-ink">{gettext("Wallet")}</h2>
                    <p class="mt-1 text-sm text-ink-muted">
                      {gettext("The balance and its state. The ledger lives in Wallets and billing.")}
                    </p>
                  </div>
                  <.link
                    :if={match?({:ok, _wallet}, @wallet)}
                    navigate={~p"/admin/billing/wallets/#{elem(@wallet, 1).id}"}
                    data-testid="admin-orgs-open-wallet"
                    class="shrink-0 text-sm font-medium text-link underline-offset-2 hover:underline"
                  >
                    {gettext("Open wallet")}
                  </.link>
                </div>

                <div
                  :if={match?({:ok, _wallet}, @wallet)}
                  data-testid="admin-orgs-detail-wallet-facts"
                >
                  <div class="flex flex-wrap items-center gap-3">
                    <span
                      class="whitespace-nowrap text-3xl font-bold tracking-tight text-ink"
                      data-testid="admin-orgs-detail-balance"
                    >
                      {BillingComponents.format_balance(elem(@wallet, 1).balance)}
                    </span>
                    <span data-testid="admin-orgs-detail-state">
                      <AdminComponents.wallet_state_badge balance_cents={elem(@wallet, 1).balance} />
                    </span>
                  </div>
                  <p
                    :if={elem(@wallet, 1).created_at}
                    class="mt-1 text-sm text-ink-muted"
                    data-testid="admin-orgs-detail-wallet-since"
                  >
                    {gettext("Wallet since %{date}",
                      date: stamp_text(elem(@wallet, 1).created_at)
                    )}
                  </p>
                </div>

                <div :if={@wallet == :none} data-testid="admin-orgs-detail-no-wallet">
                  <%!-- The moderation grammar (a solid panel wrapping a
                  borderless empty state): the card IS the panel here. --%>
                  <.empty_state
                    title={gettext("No wallet yet.")}
                    class="border-none bg-transparent"
                  >
                    {gettext("It provisions at the org's first billing touch.")}
                  </.empty_state>
                </div>
              </.card>

              <%!-- The instances, exactly as far as the members-only read
              policy admits: a member admin sees the strip and the
              table, a non-member admin sees the scope note. --%>
              <div class="space-y-4" data-testid="admin-orgs-detail-instances">
                <h2 class="text-base font-medium text-ink">{gettext("Instances")}</h2>

                <%!-- "Newest first" describes the unsorted list: under a
                column sort the copy names the sort instead (a header
                click re-orders, the caption must not contradict it).
                It says nothing in the states with no list. --%>
                <p
                  :if={@instances_state == :ok}
                  class="text-sm text-ink-muted"
                >
                  {sort_copy(@table.sort)}
                </p>

                <%= if @instances_state == :ok do %>
                  <div :if={@instances_empty?} data-testid="admin-orgs-instances-empty">
                    <%!-- The moderation inset (the one grammar). --%>
                    <div class="rounded-panel border border-line bg-panel px-6 py-8">
                      <.empty_state
                        title={gettext("No instances yet.")}
                        class="border-none bg-transparent"
                      >
                        {gettext("Nothing has been deployed from this org.")}
                      </.empty_state>
                    </div>
                  </div>

                  <div :if={not @instances_empty?} class="space-y-3">
                    <%!-- The lifecycle strip: the counts read the SHOWN
                    page (the capped copy beside them names the cap).
                    The chips carry the design system's dot cues, the
                    SAME per-state treatment the row badges use
                    (core_components status_badge) — chip and row can
                    never disagree, and no solid hero-icon outlier
                    outshouts the quiet states. "other" is the mixed
                    bucket (error, lost, pending, in-motion) on the
                    warning rung with a static dot: attention, no
                    motion claim. Sleep is a resting state, not a
                    failure — the note says what waking costs and when
                    it happens (ADR-0036). --%>
                    <div
                      class="flex flex-wrap items-center gap-2"
                      data-testid="admin-orgs-status-strip"
                    >
                      <span class="inline-flex items-center gap-1.5 rounded-full border border-line-success bg-success-muted px-2.5 py-0.5 text-xs font-medium text-success">
                        <span class="size-1.5 rounded-full bg-current" />
                        <span data-testid="admin-orgs-strip-running">
                          {gettext("%{count} running", count: @strip.running)}
                        </span>
                      </span>
                      <span class="inline-flex items-center gap-1.5 rounded-full border border-line bg-panel-raised px-2.5 py-0.5 text-xs font-medium text-ink-muted">
                        <span data-testid="admin-orgs-strip-stopped">
                          {gettext("%{count} stopped", count: @strip.stopped)}
                        </span>
                      </span>
                      <span class="inline-flex items-center gap-1.5 rounded-full border border-line bg-primary-muted px-2.5 py-0.5 text-xs font-medium text-link">
                        <span data-testid="admin-orgs-strip-sleeping">
                          {gettext("%{count} sleeping", count: @strip.sleeping)}
                        </span>
                      </span>
                      <span class="inline-flex items-center gap-1.5 rounded-full border border-line-warning bg-warning-muted px-2.5 py-0.5 text-xs font-medium text-warning">
                        <span class="size-1.5 rounded-full bg-current" />
                        <span data-testid="admin-orgs-strip-other">
                          {gettext("%{count} other", count: @strip.other)}
                        </span>
                      </span>
                    </div>

                    <p
                      :if={@strip.sleeping > 0}
                      class="text-sm text-ink-muted"
                      data-testid="admin-orgs-sleep-note"
                    >
                      {gettext(
                        "Sleeping instances wake on the next visit and bill storage only while asleep."
                      )}
                    </p>

                    <%!-- The data table (#501): the shared component owns
                    the chrome, the tracks, the floor, the sort headers,
                    and the pagination. Live broadcasts re-stream rows
                    through the component unchanged. --%>
                    <AdminDataTable.data_table
                      id="admin-orgs-instances-table"
                      items={@streams.instances}
                      columns={@columns}
                      meta={table_meta(@table)}
                    >
                      <:cell :let={instance} col={:instance}>
                        <div data-testid={"admin-orgs-instance-#{instance.id}"}>
                          <p class="truncate font-medium text-ink">{instance.name}</p>
                          <p class="truncate font-mono text-xs text-ink-muted">
                            {instance.slug}
                          </p>
                        </div>
                      </:cell>

                      <:cell :let={instance} col={:app}>
                        <div data-testid={"admin-orgs-app-#{instance.id}"}>
                          <p class="truncate text-sm text-ink">
                            {instance.app_version.app.name}
                          </p>
                          <p class="truncate font-mono text-xs text-ink-muted">
                            v{instance.app_version.version}
                          </p>
                        </div>
                      </:cell>

                      <:cell :let={instance} col={:status}>
                        <span data-testid={"admin-orgs-status-#{instance.id}"}>
                          <.status_badge status={instance.status} />
                        </span>
                      </:cell>

                      <:cell :let={instance} col={:allocation}>
                        <%!-- Truncate, but never hide: the title
                        carries the full allocation the ellipsis
                        clips (a shorn "8 CPU · 65536 MB · 102…"
                        reads as a different instance). --%>
                        <span
                          class="block truncate text-xs text-ink-muted"
                          title={AdminComponents.instance_allocation_text(instance)}
                          data-testid={"admin-orgs-allocation-#{instance.id}"}
                        >
                          {AdminComponents.instance_allocation_text(instance)}
                        </span>
                      </:cell>

                      <:cell :let={instance} col={:created}>
                        <span
                          class="text-sm text-ink-muted"
                          data-testid={"admin-orgs-created-#{instance.id}"}
                        >
                          {stamp_text(instance.created_at)}
                        </span>
                      </:cell>
                    </AdminDataTable.data_table>
                  </div>
                <% end %>
              </div>

              <%!-- The org's domains (#613): the org-scoped read the
              blanket bypass admits — the platform row every instance
              create mints renders here even for orgs that never
              enabled private access, the exact rows the gateway
              detail's org-scoped-through-the-gateway view could not
              answer for. The table grammar is the gateway detail's
              (one idiom for the section). --%>
              <div class="space-y-4" data-testid="admin-orgs-detail-domains">
                <div>
                  <h2 class="text-base font-medium text-ink">{gettext("Domains")}</h2>
                  <p class="mt-1 max-w-prose text-sm text-ink-muted">
                    {gettext(
                      "The names this org serves its private instances under, including the platform row every instance create mints. Registration lives on the org's own surfaces."
                    )}
                  </p>
                </div>

                <div
                  :if={@domains_empty?}
                  class="rounded-panel border border-line bg-panel px-4 py-3"
                  data-testid="admin-orgs-domains-empty"
                >
                  <p class="text-sm font-medium text-ink">
                    {gettext("No domains registered for this org yet.")}
                  </p>
                </div>

                <%!-- The domains data table (#501): the shared component's
                chrome, tracks, floor, sort headers, and pagination. The
                card is a detail sub-table, so its view state rides
                session state (see @domains_sortable). --%>
                <AdminDataTable.data_table
                  :if={not @domains_empty?}
                  id="admin-orgs-domains"
                  items={@streams.domains}
                  columns={domains_columns()}
                  meta={domains_meta(@domains_table)}
                >
                  <:cell :let={domain} col={:domain}>
                    <p
                      class="truncate font-mono text-sm text-ink"
                      data-testid={"admin-orgs-domain-name-#{domain.id}"}
                    >
                      {domain.domain}
                    </p>
                  </:cell>

                  <:cell :let={domain} col={:kind}>
                    <span
                      class="text-sm text-ink-muted"
                      data-testid={"admin-orgs-domain-kind-#{domain.id}"}
                    >
                      {kind_label(domain.kind)}
                    </span>
                  </:cell>

                  <:cell :let={domain} col={:state}>
                    <span data-testid={"admin-orgs-domain-state-#{domain.id}"}>
                      <%!-- The house badge size, no overrides — these
                      pills carry Failed and must not read dinkier than
                      their neighbors (the review's scale note). --%>
                      <AdminComponents.domain_state_badge state={domain.state} />
                    </span>
                  </:cell>

                  <:cell :let={domain} col={:registered}>
                    <span
                      :if={domain.registered_at}
                      class="text-sm text-ink-muted"
                      data-testid={"admin-orgs-domain-registered-#{domain.id}"}
                    >
                      {stamp_text(domain.registered_at)}
                    </span>
                  </:cell>
                </AdminDataTable.data_table>
              </div>
            </div>
          </div>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
