defmodule FluxVale.Infrastructure.Instance do
  @moduledoc """
  An Instance — an instance *of* a catalog `AppVersion` — is FluxVale's
  unit of customer workload: an entire `fluxvale-app-<id>` namespace, not
  a Pod (ADR-0005). Created as a snapshot of the AppVersion's deploy
  blueprint; driven by a state machine
  (`pending → deploying → starting → running ⇄ stopped`, with `running →
  sleeping → starting` as the platform-initiated, traffic-reversible
  idle loop — #203, ADR-0036; `error` from any
  state; `deleting`; `lost` when the namespace vanished externally —
  metering parked, the owner re-deploys or tears down, #196) through
  four AshOban triggers:

  - `:deploy` — one-shot; creates the namespace's K8s resources
    (Namespace, RoleBinding, ResourceQuota, NetworkPolicy, PVC, Secret,
    Deployment, Service, IngressRoute; a file-access instance adds the
    `file-access` Secret, `dav` Service, and `app-dav` IngressRoute,
    #190) and lands `:starting`
  - `:reconcile_status` — every minute; mirrors Deployment readiness
    into `status` — the only writer of `:running` — demotes on failed
    rollouts, times out stuck deploys
  - `:settle_usage` — every 15 min; accrues the flat rate over elapsed
    time against the org wallet (#121, ADR-0005 Am. 1 / ADR-0028) —
    see `Instance.PerformSettle`
  - `:teardown` — one-shot; deletes the K8s resources, hard-deletes the
    row on success, retries transient failures

  Metering anchors (`running_since`/`running_until`,
  `storage_metering_since`) are maintained by transitions and consumed
  by settlement; the pricing snapshot (`size`, `grandfathered_*`)
  prices the accrual — creation-time cents for the first year, then
  the live Size row (or, for a sizeless custom allocation, the live
  anchor formula from its own allocation — #186) after (settled on
  #121).

  Allocation (`cpu_cores`/`memory_mb`/`storage_gb`) is user-choosable
  at create (#180): the AppVersion's defaults are the advisory
  recommendation (DeriveFromAppVersion applies them when the creator
  sends none), the attribute constraints are the hard floors, and the
  below-recommendation acknowledgment is a wizard concern — the
  resource floors below the recommendation, it doesn't gate on it.

  `slug` doubles as the DNS subdomain (`<slug>.<instances_base_domain>`)
  and is haikunate-generated per cluster (v1 port). `stop`/`start` are
  synchronous scale-to-zero/one; `sleep` is the idle sweep's
  platform-initiated scale-to-zero (#203 — edges re-point at the wake
  endpoint, the next visitor wakes it); `delete` is the async teardown
  entry.

  Every status-writing action broadcasts the record on `instances:<id>`
  (Ash.Notifier.PubSub, #74): the LiveView status surface subscribes
  instead of polling (ADR-0002's named wrong bet; correct unclustered
  at one replica, ADR-0016 row 1).
  """

  use Ash.Resource,
    otp_app: :flux_vale,
    domain: FluxVale.Infrastructure,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshOban, AshAdmin.Resource, AshJsonApi.Resource, AshPaperTrail.Resource],
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Ash.Notifier.PubSub]

  alias Ash.Error.Changes.InvalidArgument
  alias FluxVale.Infrastructure.BackupRun
  alias FluxVale.Infrastructure.Instance.AdoptCurrentRow
  alias FluxVale.Infrastructure.Instance.AdoptCurrentRowOnSleep
  alias FluxVale.Infrastructure.Instance.AppendAllocationSnapshot
  alias FluxVale.Infrastructure.Instance.DeriveFromAppVersion
  alias FluxVale.Infrastructure.Instance.GenerateSlug
  alias FluxVale.Infrastructure.Instance.MaintainAnchors
  alias FluxVale.Infrastructure.Instance.PerformDeploy
  alias FluxVale.Infrastructure.Instance.PerformReconcile
  alias FluxVale.Infrastructure.Instance.PerformSettle
  alias FluxVale.Infrastructure.Instance.PerformTeardown
  alias FluxVale.Infrastructure.Instance.ResizeGuard
  alias FluxVale.Infrastructure.Instance.ResizePricing
  alias FluxVale.Infrastructure.Instance.ResolveCluster
  alias FluxVale.Infrastructure.Instance.SetOrganizationFromActor
  alias FluxVale.Infrastructure.Instance.StatusMarkers
  alias FluxVale.Infrastructure.Instance.StatusTransition
  alias FluxVale.Infrastructure.Instance.StorageGrowthGuard
  alias FluxVale.Infrastructure.Instance.UpdateEnv
  alias FluxVale.Infrastructure.Instance.ValidateEnvVars
  alias FluxVale.Infrastructure.Instance.WakeMarkers
  alias FluxVale.Infrastructure.Operations.GrowStorageVolume
  alias FluxVale.Infrastructure.Operations.InstanceK8s
  alias FluxVale.Infrastructure.Operations.RenderAccessDNS
  alias FluxVale.Infrastructure.Operations.ResizeInstance
  alias FluxVale.Infrastructure.Operations.RestartInstance
  alias FluxVale.Infrastructure.Operations.SetExposure
  alias FluxVale.Infrastructure.Operations.SleepInstance
  alias FluxVale.Infrastructure.Operations.StartInstance
  alias FluxVale.Infrastructure.Operations.StopInstance
  alias FluxVale.Infrastructure.Operations.SyncInstanceUrlEnv
  alias FluxVale.Infrastructure.PocketIdWiring
  alias FluxVale.Infrastructure.Types.InstanceFailureReason

  # #360 (ADR-0019 §1): the instance family's wire contract — each
  # route's field list is deliberate, public attributes only. Scope
  # names in the route comments map slice 1's gate table. Timestamps
  # are private attributes (off every list); the uuidv7 id carries the
  # ordering. The detail set is the instance page's own surface; the
  # PATCH verbs return the same list.
  @detail_fields [
    :id,
    :name,
    :slug,
    :namespace,
    :status,
    :exposure,
    :always_on,
    :image,
    :port,
    :healthcheck_path,
    :storage_mount_path,
    :file_access,
    :cpu_cores,
    :memory_mb,
    :storage_gb,
    :deployed_at,
    :url
  ]

  # The collection surface's key set — one list, two routes (the
  # actor-wide read and #770's org-scoped read).
  @list_fields [
    :id,
    :name,
    :slug,
    :namespace,
    :status,
    :exposure,
    :always_on,
    :deployed_at
  ]

  json_api do
    type("instance")

    # #179/#360: the raw status_message is the admin-only technical
    # trail (the page derives plain copy from the status atom — "the
    # raw status_message never renders to non-admins"), and env_vars
    # carries whatever the deployer typed, credentials included — no
    # page renders it back. hide_fields takes both off EVERY response
    # (default lists and ?fields[instance]= sparse requests alike);
    # the API is an all-audiences surface.
    hide_fields([:status_message, :env_vars])

    routes do
      # instances:read
      index(:list_for_actor,
        route: "/instances",
        default_fields: @list_fields
      )

      # instances:read — #770: the org-scoped collection, so an agent
      # can list one organization's instances (and count them for the
      # onboarding read) without paging the actor's whole set. The
      # read policy scopes through the org membership; a non-member
      # org answers the policy's empty set, never a leak.
      index(:list_for_organization,
        route: "/organizations/:organization_id/instances",
        default_fields: @list_fields
      )

      # instances:read
      get(:get_by_id, route: "/instances/:id", default_fields: @detail_fields)

      # instances:read — #731 T2: the slug lookup. Slug is unique only
      # per cluster ([:slug, :cluster_id]), so a multi-cluster caller
      # passes the org; a slug that still matches more than one row is
      # Ash's honest MultipleResults refusal, never an arbitrary pick.
      # The extra segment keeps the path clear of /instances/:id.
      get(:get_by_slug, route: "/instances/by-slug/:slug", default_fields: @detail_fields)

      # instances:write — the generic :create (#362, the CLI's deploy
      # command). The action's accept list is name, cpu_cores,
      # memory_mb, storage_gb, env_vars, app_version_id — the cluster
      # and the deploy blueprint stay derived server-side; the org is
      # caller-namable via the organization_id argument (member-fenced,
      # #408). env_vars on the wire (#482): the INPUT path is the
      # write-only :env_vars argument — hide_fields strips the
      # attribute from this route's REQUEST schema too (ash_json_api
      # applies it in both directions), but arguments answer to
      # public?, not hide_fields, so the argument renders in the
      # request schema and replaces the whole map. The OUTPUT path
      # stays closed: hide_fields keeps env_vars off every response —
      # set here, never echoed.
      post(:create, route: "/instances", default_fields: @detail_fields)

      # instances:write — the update actions accept no/limited input;
      # the body may carry an empty attributes object.
      patch(:deploy, route: "/instances/:id/deploy", default_fields: @detail_fields)
      patch(:stop, route: "/instances/:id/stop", default_fields: @detail_fields)
      patch(:start, route: "/instances/:id/start", default_fields: @detail_fields)
      patch(:set_always_on, route: "/instances/:id/always-on", default_fields: @detail_fields)
      patch(:set_exposure, route: "/instances/:id/exposure", default_fields: @detail_fields)

      # instances:write — the stopped-first resize (#493).
      patch(:resize, route: "/instances/:id/resize", default_fields: @detail_fields)

      # instances:write — #731 T1: in-place env merge (set + remove).
      # Input is write-only: env_vars stays hide_fields'd off every
      # response, and the action returns the standard detail document.
      patch(:update_env, route: "/instances/:id/env", default_fields: @detail_fields)

      # instances:write, #998: the member restart roll. The row stays
      # running through the rollout and restarted_at is non-public, so
      # the answer is the standard detail document, unchanged in shape.
      patch(:restart, route: "/instances/:id/restart", default_fields: @detail_fields)

      # instances:write — the generic :delete the UI calls (async
      # teardown), NOT destroy :destroy.
      route(:delete, "instances/:id", :delete)

      # backups:write — the panel's "Back up now" / "Restore latest".
      route(:post, "instances/:id/backup-runs", :run_backup)
      route(:post, "instances/:id/backup-runs/:backup_run_id/restore", :restore_backup)

      # instances:write — #597 S4 / #731 T3: wire this instance's sign-in
      # to an org PocketID. Body: the PocketID instance id. A
      # pre-deploy row ships the env on its next deploy; a deployed row
      # rides the retrofit (row + live workload). Returns the wiring row
      # (ids only — the secret lives in the instance's env, never on the
      # wire).
      route(:post, "instances/:id/connect-pocketid", :connect_pocketid)

      # instances:write — #731 T3: unwire (idempotent: no wiring is a
      # success with client_deleted false) and rotate the client secret.
      route(:post, "instances/:id/disconnect-pocketid", :disconnect_pocketid)

      route(:post, "instances/:id/rotate-pocketid-secret", :rotate_pocketid_secret)
    end
  end

  # #776: the trigger's queue filter and the reconciler's recovery gate
  # read the SAME list — a healthy workload may clear these failures.
  @recoverable_error_reasons InstanceFailureReason.recoverable()

  # #820: the parking window — one number for the trigger fragment and the park predicate.
  @reconcile_park_window_seconds 3600

  oban do
    triggers do
      trigger :deploy do
        action(:perform_deploy)
        queue(:deployments)
        scheduler_cron(false)
        on_error(:mark_deploy_error)
        worker_module_name(__MODULE__.Deploy.Worker)
        scheduler_module_name(__MODULE__.Deploy.Scheduler)
      end

      trigger :reconcile_status do
        action(:perform_reconcile)
        queue(:reconciler)
        scheduler_cron("* * * * *")

        # #776: :error joins the reconciled set only for the unintended
        # failures the reconciler may clear; intent-bearing failures and
        # deploy_failed (retry owns it) stay out of the queue.
        # #820: parked rows stay out — parking bounds the cadence, the
        # window readmits for external healing. Ecto pins fragment's
        # first arg to a literal string (no attribute/interpolation), so
        # 3600 repeats here — change together with
        # @reconcile_park_window_seconds.
        where(
          expr(
            status in [:deploying, :starting, :running, :no_capacity, :error] and
              (status != :error or is_nil(failure_reason) or
                 failure_reason in ^@recoverable_error_reasons) and
              (is_nil(reconcile_parked_at) or
                 fragment("? < now() - interval '3600 seconds'", reconcile_parked_at))
          )
        )

        worker_module_name(__MODULE__.Reconcile.Worker)
        scheduler_module_name(__MODULE__.Reconcile.Scheduler)
      end

      # ADR-0005's fourth trigger (decided on #73, shipped with #121):
      # flat-rate accrual against the org wallet — see PerformSettle.
      trigger :settle_usage do
        action(:perform_settle)
        queue(:settler)
        scheduler_cron("*/15 * * * *")
        where(expr(not is_nil(storage_metering_since)))
        worker_module_name(__MODULE__.Settle.Worker)
        scheduler_module_name(__MODULE__.Settle.Scheduler)
      end

      trigger :teardown do
        action(:perform_teardown)
        queue(:deployments)
        scheduler_cron(false)
        on_error(:mark_teardown_error)
        worker_module_name(__MODULE__.Teardown.Worker)
        scheduler_module_name(__MODULE__.Teardown.Scheduler)
      end
    end
  end

  admin do
    # The operator table: whose instance, its name, its lifecycle
    # status, and where it lives. The dense operational fields stay on
    # the record page.
    table_columns([:organization, :name, :status, :namespace])
  end

  postgres do
    table("instances")
    repo(FluxVale.Repo)

    # ADR-0032 §3: no DB-side id default — ids are Ash's job (see User).
    migration_defaults(id: "nil")
  end

  # The audit trail (#645, ADR-0048): the plan's one complete config
  # posture — the mixin line is mandatory (it carries the read policy,
  # the indexes, the actor label). version_extensions attaches the
  # Policy authorizer that policy rides on. Rationale lives in the
  # ADR, not here.
  paper_trail do
    primary_key_type(:uuid_v7)
    change_tracking_mode(:changes_only)
    store_action_name?(true)
    store_action_inputs?(true)
    sensitive_attributes(:redact)
    # Decision two (ADR-0048): the edge beacon's :touch bookmark and
    # the settle tick's metering cursors (:settle_anchors, every 15
    # min) are machine-cadence stamps, not audit facts — the Post
    # counters stance. ignore_attributes filters the diff, but 0.8.1's
    # write trigger is the changeset's changed? flag, so the two
    # actions are silenced by name too. State-machine fields and the
    # wake clocks stay versioned.
    ignore_attributes([
      :created_at,
      :updated_at,
      :last_used_at,
      :unbilled_running_usec,
      :storage_metering_since
    ])

    ignore_actions([:touch, :settle_anchors])
    reference_source?(false)
    create_version_on_destroy?(true)
    operation_id_field(:operation_id)
    mixin({FluxVale.PaperTrail.VersionMixin, :version_resource, []})
    version_extensions(authorizers: [Ash.Policy.Authorizer])

    belongs_to_actor(:user, FluxVale.Identity.User,
      domain: FluxVale.Identity,
      on_delete: :nilify
    )
  end

  policies do
    # Trigger-fired actions run actorless in the Oban context (v1 stance,
    # fluxvale-ozu): the user-facing entry actions carry the checks.
    bypass AshOban.Checks.AshObanInteraction do
      description("AshOban trigger interactions bypass actor policies")
      authorize_if(always())
    end

    # The blanket authority (#644, ADR-0047): platform admins see and do
    # everything — but never through the machine API (the second
    # condition), so PAT callers fall through to the policies below
    # with today's semantics.
    bypass [FluxVale.Checks.ActorIsPlatformAdmin, FluxVale.Checks.CallOutsideMachineApi] do
      description("Platform admins see and do everything (#644)")
      authorize_if(always())
    end

    policy action_type(:read) do
      description("Members read their org's instances")
      authorize_if(relates_to_actor_via([:organization, :members]))
    end

    policy action_type(:create) do
      description(
        "#124's deploy gate: any signed-in actor with a funded org wallet creates instances into an org they belong to (the named-org context or the personal default, #408) — policy-land, so the API can't bypass it"
      )

      forbid_unless(actor_present())

      # The membership fence for the NAMED org (#408): the tenancy change
      # sets organization_id from the create's argument before policies
      # run, so this reads the org the row will carry — a non-member
      # naming a funded org is Forbidden, the wallet check alone would
      # let them through. (The row-scoped relate fence is unreliable on
      # creates — see the check's moduledoc.)
      forbid_unless(FluxVale.Checks.ActorIsOrganizationMember)
      authorize_if(FluxVale.Checks.ActorOrgWalletFunded)
    end

    # The member-reachable updates, named per-action: a broad
    # action_type(:update) policy beside the gated ones would OR the
    # gate away (policies are OR'd) — and deploy/start spend too
    # (#124: "new instance deploys blocked at balance ≤ 0" covers the
    # pending/error retry path, not just fresh creates).
    policy action(:deploy) do
      description("Deploy/retry needs membership AND a funded wallet (#124)")
      forbid_unless(relates_to_actor_via([:organization, :members]))
      authorize_if(FluxVale.Checks.ActorOrgWalletFunded)
    end

    policy action(:settle_anchors) do
      description("System-only: settlement cursor writes (authorize?: false)")
      forbid_if(always())
    end

    # #203: the sleep sweep and edge beacon run actorless — the same
    # system-only posture. A member wanting their instance down has
    # `stop`; sleep is the platform's call.
    policy action(:sleep) do
      description("System-only: the idle sweep's sleep (authorize?: false)")
      forbid_if(always())
    end

    policy action(:touch) do
      description("System-only: the edge beacon's idle-clock write (authorize?: false)")
      forbid_if(always())
    end

    policy action(:set_always_on) do
      description("Members toggle their org's instance always-on (#203)")
      authorize_if(relates_to_actor_via([:organization, :members]))
    end

    policy action(:set_exposure) do
      description("Members toggle their org's instance exposure (#265)")
      authorize_if(relates_to_actor_via([:organization, :members]))
    end

    policy action(:update_env) do
      description("Members update their org's instance env in place (#731)")
      authorize_if(relates_to_actor_via([:organization, :members]))
    end

    policy action(:stop) do
      description("Members stop their org's instances")
      authorize_if(relates_to_actor_via([:organization, :members]))
    end

    # #998: the stop posture. Membership only, no funded-wallet gate
    # (the gate marks spend-creating verbs, and a restart spends
    # nothing: no status, no anchor, no Size, no wallet write).
    policy action(:restart) do
      description("Members restart their org's running instances (#998)")
      authorize_if(relates_to_actor_via([:organization, :members]))
    end

    policy action(:start) do
      description("Resume needs membership AND a funded wallet (#124)")
      forbid_unless(relates_to_actor_via([:organization, :members]))
      authorize_if(FluxVale.Checks.ActorOrgWalletFunded)
    end

    policy action(:resize) do
      description(
        "Re-allocation needs membership AND a funded wallet (#124 — resize changes burn like a fresh start)"
      )

      forbid_unless(relates_to_actor_via([:organization, :members]))
      authorize_if(FluxVale.Checks.ActorOrgWalletFunded)
    end

    policy action_type(:destroy) do
      description("Members destroy their org's instances")
      authorize_if(relates_to_actor_via([:organization, :members]))
    end

    policy action(:delete) do
      description("Ownership is enforced by the authorized get_by_id read inside the action")
      authorize_if(actor_present())
    end

    # #360: the API's backup verbs — the :delete posture. Ownership and
    # the wallet gates bite inside the run (the authorized get_by_id,
    # then the operation's own guards).
    policy action([:run_backup, :restore_backup]) do
      description("Ownership is enforced by the authorized get_by_id read inside the action")
      authorize_if(actor_present())
    end

    # #597 S4: the wiring verbs join the backup posture — ownership is
    # the authorized get_by_id inside (the operations add the org
    # fence against the PocketID's own org, the status guard, and the
    # custody requirement). #731 T3 adds disconnect and rotate.
    policy action([:connect_pocketid, :disconnect_pocketid, :rotate_pocketid_secret]) do
      description("Ownership is enforced by the authorized get_by_id read inside the action")
      authorize_if(actor_present())
    end
  end

  pub_sub do
    # Phoenix.PubSub's registered-name style: module Phoenix.PubSub +
    # name FluxVale.PubSub calls Phoenix.PubSub.broadcast/3 with the
    # app's pubsub as the first arg (application.ex's child).
    module(Phoenix.PubSub)
    name(FluxVale.PubSub)

    # #74: every state-machine writer lands on instances:<id>.
    # :update_status is the system funnel — the deploy/reconcile/teardown
    # workers and stop/start/delete all write through it. :deploy and the
    # two error handlers write status outside the funnel; :destroy covers
    # teardown's hard delete, the one status change that never passes
    # through it (a :deleting instance's page needs the event to leave).
    # The funnel's and :deploy's publishes are pinned in
    # instance_pub_sub_test; the error handlers' publishes ride the same
    # DSL (their actions run in #73's on_error tests — under inline
    # testing a trigger crash escapes to the caller, so they can't be
    # observed there).
    publish(:update_status, ["instances", :id])
    publish(:deploy, ["instances", :id])
    # #493: a resize moves the row's allocation — every other open tab
    # must re-read it (the panel resets on a seed mismatch), so it lands
    # on the same topic.
    publish(:resize, ["instances", :id])
    # #250: an online storage growth moves the row's allocation and
    # pricing — every open tab must re-read the instance, like the
    # resize's publish.
    publish(:grow_storage, ["instances", :id])
    # #998: a restart moves no status, but every open tab must re-read
    # the row for its restarted_at line (the resize publish's stance).
    publish(:restart, ["instances", :id])
    publish(:mark_deploy_error, ["instances", :id])
    publish(:mark_teardown_error, ["instances", :id])
    publish(:destroy, ["instances", :id])

    # #996: the member toggles write the row without touching the status
    # funnel — without these a second open page on the instance (another
    # tab, or the API's caller) keeps its toggle state until a reload. The
    # show page's generic clause re-reads on any instance notification, so
    # the per-instance topic is the whole fix.
    publish(:set_always_on, ["instances", :id])
    publish(:set_exposure, ["instances", :id])
    publish(:update_env, ["instances", :id])

    # #996: the create is the one change a list cannot see — no open
    # session holds the new row's instances:<id> topic, so it rides the
    # org's collection topic instead (the org id is on the record before
    # the notification fires: SetOrganizationFromActor runs in the
    # action). List pages subscribe to their actor's orgs and re-read.
    publish(:create, ["instances", "org", :organization_id])
  end

  attributes do
    uuid_v7_primary_key(:id)

    attribute :name, :string do
      allow_nil?(false)
      public?(true)
    end

    # Haikunate-generated (GenerateSlug); doubles as the DNS subdomain.
    attribute :slug, :string do
      allow_nil?(false)
      public?(true)
    end

    # fluxvale-app-<id>, set on deploy (nil = never deployed) — the
    # ADR-0005 namespace convention.
    attribute :namespace, :string do
      public?(true)
    end

    # Blueprint snapshot from the AppVersion (DeriveFromAppVersion) —
    # allow_nil? true + explicit presence validations: derived fields
    # must not trip auto-validations before changes run (v1 pattern).
    attribute :image, :string do
      public?(true)
    end

    attribute :port, :integer do
      public?(true)
    end

    attribute :healthcheck_path, :string do
      public?(true)
    end

    # Where the deployer mounts the data PVC (#189) — snapshotted from
    # the AppVersion's blueprint (DeriveFromAppVersion) like image/port.
    # Defaults to "/data" so rows created before this column existed
    # (and any path the derive doesn't set) keep mounting where the old
    # hard-coded deployer mounted them.
    attribute :storage_mount_path, :string do
      allow_nil?(false)
      default("/data")
      public?(true)
    end

    # File access snapshot (#190, ADR-0035): copied from the App's
    # catalog-declared `file_access` at create (DeriveFromAppVersion) —
    # the deploy op reads it to decide the WebDAV sidecar. Snapshot
    # stance like image/port: a later catalog edit never re-specs a
    # running Instance; the sidecar lands on the next deploy instead.
    attribute :file_access, :boolean do
      allow_nil?(false)
      default(false)
      public?(true)
    end

    # Bundled backing services (#612, ADR-0045): the version's
    # declarations resolved against the platform registry at create
    # (DeriveFromAppVersion) — exact image pin + render constants
    # frozen on the row, so a registry bump can never re-spec a live
    # instance (D2). The deployer and the resize render from THIS, not
    # the version or the registry; [] = none (every existing entry).
    # System-written only; off the wire (no route lists it, public?
    # false keeps it off sparse fieldsets).
    attribute :backing_services,
              {:array, FluxVale.Infrastructure.Types.BackingServiceSnapshot} do
      allow_nil?(false)
      default([])
      public?(false)
    end

    attribute :status, FluxVale.Infrastructure.Types.InstanceStatus do
      allow_nil?(false)
      default(:pending)
      public?(true)
    end

    attribute :status_message, :string do
      public?(true)
    end

    # #179: the closed failure classification the user-facing copy maps
    # through. Technical detail stays in status_message (admin-only
    # reveal); non-admins get copy derived from this atom. nil on
    # non-error rows — set only by :error writes, cleared on recovery.
    attribute :failure_reason, FluxVale.Infrastructure.Types.InstanceFailureReason do
      public?(false)
    end

    # Staleness signal for the reconcile timeout — set when a deploy is
    # enqueued, not on every write (updated_at bumps on no-op reconciles).
    attribute :deployed_at, :utc_datetime_usec do
      public?(true)
    end

    # Metering anchors (ADR-0005 Am. 1 / ADR-0008 §2): running_since
    # opens the current running interval (nil whenever not running);
    # unbilled_running_usec carries running time closed by a stop but
    # not yet settled — integer microseconds of TIME, so stop/start
    # churn inside one tick can never drop an interval. Storage
    # metering spans stop/start (the PVC persists) and doubles as the
    # settlement cursor. Internal — only transitions and settlement
    # write them.
    attribute :running_since, :utc_datetime_usec do
      public?(false)
    end

    attribute :unbilled_running_usec, :integer do
      public?(false)
      allow_nil?(false)
      default(0)
      constraints(min: 0)
    end

    attribute :storage_metering_since, :utc_datetime_usec do
      public?(false)
    end

    # #196: when reconciliation detected the external deletion that
    # parked the anchors — the billing-stop audit moment (admin-only
    # display; nil except on :lost rows, cleared on re-deploy).
    attribute :lost_detected_at, :utc_datetime_usec do
      public?(false)
    end

    # #182: when this episode ENTERED :error — StatusMarkers stamps it on
    # the entering transition and clears it on the leaving one (one
    # changeset as the transition counter's emission), so the
    # stuck-in-error gauge can scope to RECENT errors and permanent
    # zombies (stale stamps) can never page. Same-status writes never
    # touch it (the reconcile no-ops that bump updated_at don't refresh
    # recency). nil off :error; nil also on undated pre-backfill rows —
    # the gauge's comparison excludes NULL, and an unknown entry time
    # must not page.
    attribute :errored_at, :utc_datetime_usec do
      public?(false)
    end

    # #203 (ADR-0036): the idle clock's bookmark — the last edge traffic
    # this instance saw. Written by the edge beacon (debounced — at most
    # one write per window however hot the traffic) and reset on every
    # `:running` entry; the idle sweep sleeps `:running` rows whose
    # marker is older than `idle_sleep_after_seconds` (re-read right
    # before sleeping, so the decision is at most one debounce window
    # stale). Internal: probes and monitors must not move it (the
    # beacon filters them by name).
    attribute :last_used_at, :utc_datetime_usec do
      public?(false)
    end

    # #232: the wake-latency clocks — requested stamped by `start` from
    # `:sleeping` (the request instant; nothing else records it),
    # promoted stamped by the status write landing `:starting` (post
    # scale-ack), both cleared on `:running` (after boot/total emit) and
    # on any transition a wake can't complete through. WakeMarkers
    # owns them; internal like the anchors.
    attribute :wake_requested_at, :utc_datetime_usec do
      public?(false)
    end

    attribute :wake_promoted_at, :utc_datetime_usec do
      public?(false)
    end

    # #820: reconcile parking trail — `reconcile_repaired_at` anchors the
    # repair's grace window; `reconcile_parked_at` parks a no-progress
    # row out of the reconcile queue (readmitted after the window, so
    # external healing still lands). Both cleared by every `update_status`
    # write. Internal, like the anchors.
    attribute :reconcile_repaired_at, :utc_datetime_usec do
      public?(false)
    end

    attribute :reconcile_parked_at, :utc_datetime_usec do
      public?(false)
    end

    # #998: when a member last restarted the app through the `:restart`
    # verb. nil = never (every pre-feature row stays nil). The other
    # restart writers (the env action's post-commit roll, the
    # reconciler's repair) never touch it, so this is the member verb's
    # marker alone. Internal, like the timestamps it sits beside.
    attribute :restarted_at, :utc_datetime_usec do
      public?(false)
    end

    # #203 (ADR-0036 Am. 2, #261): the owner's opt-out of scale-to-zero
    # — the idle sweep skips always-on rows. No premium tier (owner
    # decision, Oct 26): always-on instances simply never stop accruing
    # the running rate.
    attribute :always_on, :boolean do
      allow_nil?(false)
      default(false)
      public?(true)
    end

    # #265: the network-isolation primitive — `:public` serves the
    # hostname at the edge (today's behavior, the default), `:private`
    # has no public route and denies namespace ingress from the edge
    # (in-cluster paths — panel, sweeps, backups, health — never rode
    # the edge exception). Provider-agnostic by decision: the state
    # names reachability, not an access provider; a future access
    # layer attaches to `:private` without schema change.
    attribute :exposure, FluxVale.Infrastructure.Types.InstanceExposure do
      allow_nil?(false)
      default(:public)
      public?(true)
    end

    # #265 (PR #267 review rounds 1-2): the toggle side of the
    # deploy/exposure serialization. `set_exposure` carries
    # `optimistic_lock(:version)` so the slower of two racing toggles
    # fails cleanly (StaleRecord → the panel's flash owns the retry).
    # The deploy side does not race the row at all: `perform_deploy`
    # re-reads it FOR UPDATE inside its own transaction (AdoptCurrentRow)
    # and converges on the row's current posture — an optimistic lock
    # there would CANCEL the job (AshOban's StaleRecord mapping) and
    # strand the row in :deploying. Both actions hold the row lock
    # across their synchronous cluster applies, so Postgres serializes
    # the two k8s windows instead of letting them interleave.
    attribute :version, :integer do
      allow_nil?(false)
      default(1)
      public?(false)
    end

    # Pricing snapshot (#121/#186): creation-time cents price the
    # accrual until grandfathered_until lapses (created_at + 1 year),
    # then settlement reads the live Size row by size_id — or the live
    # anchor formula from this instance's allocation for a custom
    # (sizeless) snapshot. Snapshot lands at create
    # (DeriveFromAppVersion) — price and clock from one moment. Null
    # with no size on pre-#121 rows whose version lost its size: an
    # unpriced instance accrues nothing (settle no-ops, loudly
    # logged).
    attribute :grandfathered_until, :utc_datetime_usec do
      public?(false)
    end

    attribute :grandfathered_monthly_cents, :integer do
      public?(false)
      constraints(min: 0)
    end

    attribute :grandfathered_stopped_monthly_cents, :integer do
      public?(false)
      constraints(min: 0)
    end

    # Allocation is user-choosable at create (#180): the AppVersion's
    # defaults are the advisory recommendation, not a ceiling or floor.
    # Derived-field pattern (see image/port): allow_nil? + presence
    # below — DeriveFromAppVersion fills them from the creator's choice
    # or the version's defaults, so no static default here to collide
    # with the derive. The constraints are the hard platform floors —
    # the same legal-allocation bounds Size holds (its own attribute
    # notes), so a below-recommendation pick can go as low as a
    # size-shaped allocation and no lower.
    attribute :cpu_cores, :decimal do
      public?(true)
      # Same numeric-encode safety stance as the maxima below: a
      # finite-but-huge Decimal (1e400000) passes greater_than: 0 and
      # then crashes the Postgrex write.
      constraints(greater_than: 0, max: 64)
    end

    # The maxima are bigint-encode safety (Postgrex raises past
    # 2^63-1 — a plainly-typed big number must fail validation, not
    # crash the writer) with headroom over any current box; not
    # capacity promises. Revisit when bigger boxes exist.
    attribute :memory_mb, :integer do
      public?(true)
      constraints(min: 1, max: 65_536)
    end

    attribute :storage_gb, :integer do
      public?(true)
      # 0 stays legal — config-only apps (Size's own stance).
      constraints(min: 0, max: 10_240)
    end

    # Merged env (catalog defaults under user values), string values —
    # the k8s Secret's exact contents. sensitive?: bundled backing
    # services generate credentials into env vars, so the trail
    # redacts the map (#645, ADR-0048) — the live values stay on the
    # row, the marker says they existed.
    attribute :env_vars, :map do
      allow_nil?(false)
      default(%{})
      public?(true)
      sensitive?(true)
    end

    create_timestamp(:created_at)
    update_timestamp(:updated_at)
  end

  relationships do
    belongs_to :organization, FluxVale.Accounts.Organization do
      # allow_nil? true + presence validation: SetOrganizationFromActor
      # resolves it from the create's named-org context or the actor's
      # membership before validations run (derived-field pattern). The
      # org is the single ownership axis (#119) — instances have no user
      # FK.
      public?(true)
    end

    belongs_to :cluster, FluxVale.Infrastructure.Cluster do
      # Same derived-field pattern as :organization (ResolveCluster pins it).
      public?(true)
    end

    belongs_to :app_version, FluxVale.Catalog.AppVersion do
      allow_nil?(false)
      public?(true)
    end

    # The priced unit snapshot (#121): the version's recommended_size at
    # create. Allocation already snapshots; the size rides along so a
    # later version re-point can't reprice a running instance's live
    # reads after the grace lapses.
    belongs_to :size, FluxVale.Pricing.Size do
      public?(false)
    end
  end

  actions do
    defaults([:read])

    create :create do
      accept([:name, :cpu_cores, :memory_mb, :storage_gb, :env_vars, :app_version_id])

      # The create's org context (#408): naming an org deploys into it
      # (member-fenced by the create policy); leaving it nil keeps the
      # actor's personal org as the default.
      argument(:organization_id, :uuid, allow_nil?: true)

      # #482: the wire's env_vars intake — the write-only ARGUMENT (the
      # attribute is hide_fields'd off the wire in both directions).
      # Ash routes a same-named input to the argument first, so every
      # env_vars input — wire or internal caller — lands here: present
      # replaces the whole map on the attribute BEFORE
      # DeriveFromAppVersion merges the catalog defaults under it;
      # absent keeps the attribute default (%{}) as before.
      # sensitive?: the trail redacts the argument's value too
      # (#645, ADR-0048) — generated credentials ride these maps.
      argument(:env_vars, :map, allow_nil?: true, public?: true, sensitive?: true)

      change(fn changeset, _context ->
        case Ash.Changeset.get_argument(changeset, :env_vars) do
          nil -> changeset
          env_vars -> Ash.Changeset.force_change_attribute(changeset, :env_vars, env_vars)
        end
      end)

      change(SetOrganizationFromActor)
      change(ResolveCluster)
      change(DeriveFromAppVersion)
      change(GenerateSlug)

      # ADR-0040 S1: the default hostname rides the slug — after
      # GenerateSlug, because the label IS the slug.
      change(FluxVale.Infrastructure.Instance.MintDefaultHostname)
    end

    read :get_by_id do
      description("Get an instance by id")
      get?(true)
      argument(:id, :uuid, allow_nil?: false)
      filter(expr(id == ^arg(:id)))
    end

    # #731 T2: slug is unique only per [:slug, :cluster_id], not
    # globally — the optional org narrows a multi-cluster lookup. A
    # slug that still matches more than one row refuses (Ash's
    # MultipleResults) rather than picking arbitrarily.
    read :get_by_slug do
      description("Get an instance by slug")
      get?(true)
      argument(:slug, :string, allow_nil?: false)
      argument(:organization_id, :uuid, allow_nil?: true)

      filter(
        expr(
          slug == ^arg(:slug) and
            (is_nil(^arg(:organization_id)) or organization_id == ^arg(:organization_id))
        )
      )
    end

    read :list_for_actor do
      description(
        "The actor's own instances (#74's list surface; sorted newest-first at the query) — org-scoped since #119: instances belong to the actor's org"
      )

      filter(expr(exists(organization.memberships, user_id == ^actor(:id))))
    end

    # #124's burn-rate input: every instance of an org, priced. Born a
    # system seam (the sweep runs authorize?: false); the Access tab's
    # attachable list is a member-facing caller (the read policy above
    # scopes to org members — list_for_actor stays the per-user shape).
    read :list_for_organization do
      description(
        "The org's instances (#124's runway/burn-rate input; the Access tab's attachable list)"
      )

      argument(:organization_id, :uuid, allow_nil?: false)
      filter(expr(organization_id == ^arg(:organization_id)))
    end

    read :list_for_organization_with_app do
      description(
        "The org home's instance stream: newest first, each row's app_version->app loaded"
      )

      argument(:organization_id, :uuid, allow_nil?: false)
      filter(expr(organization_id == ^arg(:organization_id)))
      prepare(build(sort: [created_at: :desc], load: [app_version: :app]))
    end

    # #597 §4.1: the SSO offer's detection read — the org's ACTIVE
    # Pocket IDs in one query: deployed (namespace pinned), not dying
    # (:deleting/:lost out), public (a private Pocket ID serves no
    # issuer — ADR-0038 §4), app_version→app slug "pocket-id".
    # Newest-deployed first: the offer's default pick and the
    # no-custody/mid-setup link target are "the most recently deployed".
    # Member-scoped by the read policy (the list_for_organization
    # posture).
    read :list_active_pocket_ids_for_organization do
      description(
        "The org's active Pocket IDs (#597 — deployed, public, not deleting/lost; newest-deployed first)"
      )

      argument(:organization_id, :uuid, allow_nil?: false)

      filter(
        expr(
          organization_id == ^arg(:organization_id) and
            app_version.app.slug == "pocket-id" and
            not is_nil(namespace) and
            status not in [:deleting, :lost] and
            exposure == :public
        )
      )

      prepare(build(sort: [deployed_at: :desc]))
    end

    update :update_status do
      description(
        "System status write — the state machine's single funnel (MaintainAnchors + StatusTransition)."
      )

      # namespace deliberately NOT accepted: it is write-once (the deploy
      # action pins fluxvale-app-<id>), and an owner-reachable write here
      # could point teardown at any namespace on the cluster. failure_reason
      # rides the same system-only posture (#179): set on :error writes,
      # nil on every other — InstanceK8s.update_status enforces the
      # pairing.
      accept([:status, :status_message, :failure_reason])
      require_atomic?(false)

      # #820: a status write is progress — clear both parking markers so
      # a transition or re-wedge resumes the fast cadence.
      change(set_attribute(:reconcile_repaired_at, nil))
      change(set_attribute(:reconcile_parked_at, nil))

      change(MaintainAnchors)
      change(WakeMarkers)
      change(StatusMarkers)

      validate(StatusTransition)
    end

    update :deploy do
      description("""
      Enqueues the background deploy job; lands :deploying with the
      namespace pinned. From :lost (#196) this is the re-deploy path —
      the anchors were parked at detection, so a fresh epoch starts.
      """)

      require_atomic?(false)
      accept([])

      change(fn changeset, _context ->
        instance = changeset.data

        if instance.status in [:pending, :error, :lost] do
          namespace = "fluxvale-app-#{instance.id}"

          changeset
          |> Ash.Changeset.force_change_attribute(:status, :deploying)
          |> Ash.Changeset.force_change_attribute(:namespace, namespace)
          |> Ash.Changeset.force_change_attribute(:status_message, "Deploying to Kubernetes...")
          |> Ash.Changeset.force_change_attribute(:failure_reason, nil)
          |> Ash.Changeset.force_change_attribute(:deployed_at, DateTime.utc_now())
          |> Ash.Changeset.force_change_attribute(:lost_detected_at, nil)
          # #232: a fresh epoch has no wake clocks (a redeployed
          # instance last woke as a different boot entirely).
          |> Ash.Changeset.force_change_attribute(:wake_requested_at, nil)
          |> Ash.Changeset.force_change_attribute(:wake_promoted_at, nil)
        else
          Ash.Changeset.add_error(
            changeset,
            "cannot deploy instance in #{instance.status} state (must be pending, error, or lost)"
          )
        end
      end)

      # The status force above is a change-time write, so this
      # change-time read sees :deploying — and the error-occupancy
      # alert reads the :error → :deploying exit this emits.
      change(StatusMarkers)

      change({AshOban.Changes.RunObanTrigger, trigger: :deploy})
    end

    update :stop do
      description("Scales the Deployment to 0 — the product's pause (storage keeps accruing).")
      require_atomic?(false)
      accept([])

      change(fn changeset, _context ->
        instance = changeset.data

        if instance.status in [:running, :no_capacity] do
          Ash.Changeset.after_action(changeset, fn _changeset, instance ->
            StopInstance.call(instance)
          end)
        else
          Ash.Changeset.add_error(
            changeset,
            "cannot stop instance in #{instance.status} state (must be running or waiting for capacity)"
          )
        end
      end)
    end

    update :start do
      description("""
      Scales the Deployment back to 1 — lands :starting; the reconciler
      confirms readiness. From `:sleeping` (#203, ADR-0036) this is the
      wake: same mechanics, same funded-wallet gate — traffic-reversible
      is `start`, nothing more.
      """)

      require_atomic?(false)
      accept([])

      change(fn changeset, _context ->
        instance = changeset.data

        if instance.status in [:stopped, :sleeping] do
          changeset
          # #232: waking from :sleeping is the SLI's subject — stamp the
          # request instant (a plain start from :stopped stays
          # markerless: the owner's cold start isn't what we promise).
          # Guarded against a promoted marker already on the row: two
          # concurrent starts both read :sleeping, and an unguarded
          # second stamp would land requested AFTER promoted —
          # inverting the clocks and silently under-measuring :total.
          |> Ash.Changeset.force_change_attribute(
            :wake_requested_at,
            if(instance.status == :sleeping and is_nil(instance.wake_promoted_at),
              do: DateTime.utc_now()
            )
          )
          |> Ash.Changeset.after_action(fn _changeset, instance ->
            StartInstance.call(instance)
          end)
        else
          Ash.Changeset.add_error(
            changeset,
            "cannot start instance in #{instance.status} state (must be stopped or sleeping)"
          )
        end
      end)
    end

    update :sleep do
      description("""
      The idle sweep's arm (#203, ADR-0036): scales the Deployment to 0
      and re-points the edge routes. For a private row that means the
      private posture (no route, ADR-0038 §2) — which is why the action
      re-reads the row FOR UPDATE before it applies anything (ADR-0039
      §7, closing ADR-0038 §6): the sweep hands it a possibly-stale
      record, and a wake-mode route minted onto a just-privatized row is
      exactly the leak this lane must not re-open. System-only — a
      member's manual pause is `stop` (sleep is platform-initiated,
      traffic-reversible; stopped is owner-initiated, owner-reversible).
      """)

      require_atomic?(false)
      accept([])

      # ADR-0039 §7: decide against the CURRENT row, and hold its lock
      # across the K8s applies so a racing toggle serializes instead of
      # being missed.
      change(AdoptCurrentRowOnSleep)

      change(fn changeset, _context ->
        instance = changeset.data

        if instance.status == :running do
          Ash.Changeset.after_action(changeset, fn _changeset, instance ->
            SleepInstance.call(instance)
          end)
        else
          Ash.Changeset.add_error(
            changeset,
            "cannot sleep instance in #{instance.status} state (must be running)"
          )
        end
      end)
    end

    update :touch do
      description("""
      System-only: the edge beacon's idle-clock bookmark write (#203).
      Debounced by the caller — one write per window per instance.
      """)

      require_atomic?(false)
      accept([])

      change(fn changeset, _context ->
        Ash.Changeset.change_attribute(changeset, :last_used_at, DateTime.utc_now())
      end)
    end

    update :set_always_on do
      description("""
      The org members' scale-to-zero opt-out toggle (#203, ADR-0036
      Am. 2) — same member posture as stop/start; the idle sweep skips
      always-on rows. No premium tier (#261): the flag is behavior,
      billing the running rate around the clock.
      """)

      require_atomic?(false)
      accept([:always_on])
    end

    # #265: exposure's cluster application is synchronous and inside
    # the action — private is the instant kill-switch, so the row may
    # not claim a posture the cluster hasn't reached: a SetExposure
    # failure fails the action (and the write), keeping row and cluster
    # honest about each other.
    update :set_exposure do
      description("""
      The org members' reachability toggle (#265): private = no public
      route + namespace ingress denied from the edge, applied
      synchronously; in-cluster management keeps working. Exposure
      itself bills nothing.
      """)

      require_atomic?(false)
      accept([:exposure])

      # PR #267 review rounds 1-2: racing toggles refuse the slower
      # one cleanly (the flash owns the retry). A racing DEPLOY does
      # not refuse this — it serializes on the row lock instead (see
      # AdoptCurrentRow), so the version only ever names toggles.
      change(optimistic_lock(:version))

      change(fn changeset, _context ->
        instance = changeset.data

        if cluster_managed?(instance) do
          # The cluster apply stays in after_action (the row may not
          # claim a posture the cluster hasn't reached — the contract
          # above). The RESOLUTION re-render (ADR-0040 §8: exposure is
          # a resolution flip) deliberately does NOT ride it: after_
          # action runs INSIDE the instance row-lock transaction, and
          # §7's lock discipline puts no cluster I/O in the serialized
          # section. The render and the URL-env re-tell (the address
          # lane's sync — the exposure flip changes which address the
          # app answers on) ride `after_transaction`'s SUCCESS branch
          # instead — after the transaction has committed, before the
          # caller sees the row; a failed (rolled-back) transaction
          # never runs either.
          changeset =
            Ash.Changeset.after_action(changeset, fn _changeset, updated ->
              case SetExposure.call(updated) do
                :ok -> {:ok, updated}
                {:error, _reason} = error -> error
              end
            end)

          Ash.Changeset.after_transaction(changeset, fn _changeset, result ->
            case result do
              {:ok, updated} ->
                RenderAccessDNS.call()
                retell_url_env(updated)
                result

              {:error, _reason} = error ->
                error
            end
          end)
        else
          changeset
        end
      end)
    end

    # #493: stopped-first re-allocation. The guard owns the checks in
    # one module (status → no-op → storage monotonic → capability),
    # settling the open interval at the in-force rate before the flip;
    # pricing reuses the create's one snapshot choice; the audit trail
    # closes era N and appends N+1. The cluster re-apply rides
    # after_action (the set_exposure contract: the row may not claim an
    # allocation the cluster hasn't reached — a failed apply rolls the
    # whole resize back).
    update :resize do
      description(
        "Stopped-first re-allocation (#493): CPU/RAM both ways, storage up-only — priced like a fresh create (fresh 1-year clock), applied to the cluster while stopped, runs at the new size on next start."
      )

      require_atomic?(false)
      accept([:cpu_cores, :memory_mb, :storage_gb])

      # Racing resizes refuse the slower one cleanly (the set_exposure
      # precedent).
      change(optimistic_lock(:version))

      change(ResizeGuard)
      change(ResizePricing)
      change(AppendAllocationSnapshot)

      change(fn changeset, _context ->
        instance = changeset.data

        if cluster_managed?(instance) do
          # The apply holds the org's wallet advisory lock (the settle
          # shares the transaction) — ADR-0043 Stopped-first owns the trade-off.
          Ash.Changeset.after_action(changeset, fn _changeset, updated ->
            case ResizeInstance.call(updated, instance.storage_gb) do
              :ok -> {:ok, updated}
              {:error, _reason} = error -> error
            end
          end)
        else
          changeset
        end
      end)
    end

    # #731 T1 (ADR-0052): the in-place env merge. The row is the truth;
    # the deployed row's live Secret is projected inside the same
    # transaction, and a rolling restart is post-commit. Input is
    # write-only (set/remove arguments; env_vars never echoes), so no
    # field on the response carries a value the caller sent.
    update :update_env do
      description("""
      Merges a set/remove env patch into the instance in place (#731):
      row + live Secret, then a post-commit rolling restart for
      running/starting. Deployer-composed keys (OIDC exact, backing
      URLs folded, instance_url_env exact) refuse a set and skip a
      remove; first-run contract env keys are fixed (set and remove
      refuse); forbidden contract keys are never settable (remove is
      cleanup). host_allowlist_env keeps the platform hostname in the
      live Secret only.
      """)

      argument(:set, :map, allow_nil?: true, public?: true, sensitive?: true)
      argument(:remove, {:array, :string}, allow_nil?: true, public?: true)
      accept([])
      require_atomic?(false)

      change(UpdateEnv)
    end

    # #998: the member restart verb. The row keeps :running through the
    # rollout (the reconciler's no-op stance carries it) and no metering
    # anchor moves (a restart is not a stop/start, the platform's own
    # doc), so the write is exactly the `restarted_at` marker. The roll
    # rides after_action INSIDE the row transaction (the set_exposure
    # contract: the row may not claim a state the cluster hasn't
    # reached), so a failed roll rolls the marker back and nothing
    # partial exists. The optimistic lock refuses the slower of two
    # racing restarts cleanly (the set_exposure precedent).
    update :restart do
      description("""
      Rolls the app in place (#998): one pod at a time within the
      existing quota, no stop/start, nothing charged. The row stays
      running. Refuses unless the instance is running.
      """)

      require_atomic?(false)
      accept([])

      change(optimistic_lock(:version))

      change(fn changeset, _context ->
        instance = changeset.data

        if instance.status == :running do
          changeset
          |> Ash.Changeset.force_change_attribute(:restarted_at, DateTime.utc_now())
          |> Ash.Changeset.after_action(fn changeset, updated ->
            case RestartInstance.call(updated, actor: changeset.context[:private][:actor]) do
              :ok ->
                {:ok, updated}

              {:error, _reason} = error ->
                error
            end
          end)
        else
          Ash.Changeset.add_error(changeset, restart_refusal(instance.status))
        end
      end)
    end

    # #250: the online storage-only growth path (the operator approval's
    # apply). System-only — no policy arm, no JSON:API route — the
    # approval operation calls it with `authorize?: false` after the
    # request's own approve policy passed. Storage only grows; the guard
    # settles the open interval at the old rate before the flip and the
    # cluster apply rides after_action (a failed apply rolls the row and
    # the audit era back).
    update :grow_storage do
      description(
        "Online storage-only growth (#250): up-only, capability-gated, priced like a fresh create; the volume grows without a pod roll (a restart may be needed to see the new space)."
      )

      require_atomic?(false)
      accept([:storage_gb])

      # Racing growths/resizes refuse the slower one cleanly (the
      # set_exposure precedent).
      change(optimistic_lock(:version))

      change(StorageGrowthGuard)
      change(ResizePricing)
      change(AppendAllocationSnapshot)

      change(fn changeset, _context ->
        instance = changeset.data

        if cluster_managed?(instance) do
          Ash.Changeset.after_action(changeset, fn _changeset, updated ->
            case GrowStorageVolume.call(updated, instance.storage_gb) do
              :ok -> {:ok, updated}
              {:error, _reason} = error -> error
            end
          end)
        else
          changeset
        end
      end)
    end

    action :delete, :struct do
      description("""
      Deletes an instance (async teardown). Deployed instances flip to
      :deleting and enqueue the AshOban :teardown trigger, which tears
      down K8s resources and hard-deletes the row on success (retries
      transient failures; on_error surfaces exhaustion as :error with a
      retry hint). Never-deployed rows (no namespace) hard-delete
      synchronously. Ownership is enforced by the authorized get_by_id
      read below (v1's fluxvale-h0l shape).
      """)

      argument(:id, :uuid, allow_nil?: false, public?: true)
      constraints(instance_of: __MODULE__)

      run(fn input, %{actor: actor, authorize?: authorize?, source_context: context} ->
        case get_by_id(input.arguments.id,
               actor: actor,
               authorize?: authorize?,
               context: context
             ) do
          {:ok, instance} ->
            cond do
              instance.status == :deleting ->
                # Already mid-teardown — don't enqueue a duplicate job.
                {:ok, instance}

              instance.namespace ->
                with {:ok, deleting} <-
                       InstanceK8s.update_status(
                         instance,
                         :deleting,
                         "Tearing down K8s resources..."
                       ) do
                  enqueue_teardown!(deleting)
                end

              true ->
                # Never deployed — hard-delete synchronously.
                case Ash.destroy(instance, actor: actor, authorize?: authorize?) do
                  :ok -> {:ok, instance}
                  # coveralls-ignore-next-line - defensive: no FK dependents.
                  {:error, _reason} = error -> error
                end
            end

          {:error, _reason} = error ->
            error
        end
      end)
    end

    # #360: the panel's "Back up now" over the wire. The UI's exact call
    # path: the page's authorized get_by_id read, then the domain seam.
    # The wallet gates (paid-once + funded) bite inside the operation —
    # one code path for the click and the nightly sweep.
    action :run_backup, :struct do
      description("Runs a manual backup now — the newest-run history row comes back.")

      argument(:id, :uuid, allow_nil?: false, public?: true)
      constraints(instance_of: BackupRun)

      run(fn input, %{actor: actor, authorize?: authorize?, source_context: context} ->
        case get_by_id(input.arguments.id,
               actor: actor,
               authorize?: authorize?,
               context: context
             ) do
          {:ok, instance} ->
            # The domain is the public seam (never the operation direct).
            case FluxVale.Infrastructure.run_instance_backup(instance, :manual) do
              {:ok, run} -> {:ok, run}
              {:error, reason} -> {:error, backup_error(reason)}
            end

          {:error, _reason} = error ->
            error
        end
      end)
    end

    # #360: the panel's "Restore latest" over the wire. The operation
    # restores the NEWEST successful snapshot (no by-id restore exists,
    # ADR-0037 §5) — the route's :backup_run_id rides as
    # expected_run_id, and the OPERATION refuses a mismatch (fence and
    # restore in one read, no gap for a racing run to slip through).
    # The actor rides the call (the operation re-reads ownership
    # through its authorized get_by_id).
    action :restore_backup, :struct do
      description("Restores the newest successful backup — the run row comes back.")

      argument(:id, :uuid, allow_nil?: false, public?: true)
      argument(:backup_run_id, :uuid, allow_nil?: false, public?: true)
      constraints(instance_of: BackupRun)

      run(fn input, %{actor: actor, authorize?: authorize?, source_context: context} ->
        case get_by_id(input.arguments.id,
               actor: actor,
               authorize?: authorize?,
               context: context
             ) do
          {:ok, instance} ->
            case FluxVale.Infrastructure.restore_instance_backup(instance,
                   actor: actor,
                   expected_run_id: input.arguments.backup_run_id
                 ) do
              {:ok, run} -> {:ok, run}
              {:error, reason} -> {:error, backup_error(reason)}
            end

          {:error, _reason} = error ->
            error
        end
      end)
    end

    # #597 S4: wire an instance's sign-in to the org's PocketID — the
    # operation's public seam (the run_backup posture: ownership is
    # the authorized get_by_id inside; every operation refusal maps
    # to honest words below). #731 T3: dispatches on the row's status —
    # not-yet-deployed rows (pending/error/lost) ship the env on their
    # next deploy (`ConnectPocketId.call/3`); deployed rows ride the
    # retrofit (row + live workload, `ConnectPocketId.retrofit/3`).
    action :connect_pocketid, :struct do
      description("""
      Mints a PocketID OIDC client for this instance and wires its sign-in env — #597. A not-yet-deployed instance (pending/error/lost) ships the env on its next deploy; a deployed one rides the retrofit (row + running workload). The PocketID instance must belong to the same org, be public, and have held-key custody.
      """)

      argument(:id, :uuid, allow_nil?: false, public?: true)
      argument(:pocket_id_instance_id, :uuid, allow_nil?: false, public?: true)
      constraints(instance_of: PocketIdWiring)

      run(fn input, %{actor: actor, authorize?: authorize?} ->
        case get_by_id(input.arguments.id, actor: actor, authorize?: authorize?) do
          {:ok, instance} ->
            # The domain is the public seam (never the operation
            # direct); both posture values propagate (the nested-call
            # rule — never hard-code either). The domain dispatches
            # pre-deploy vs deployed from the row's status.
            case FluxVale.Infrastructure.wire_pocket_id(
                   instance,
                   input.arguments.pocket_id_instance_id,
                   actor: actor,
                   authorize?: authorize?
                 ) do
              {:ok, wiring} -> {:ok, wiring}
              {:error, reason} -> {:error, wiring_error(reason)}
            end

          {:error, _reason} = error ->
            error
        end
      end)
    end

    # #731 T3: the wiring's teardown over the wire. Ownership is the
    # authorized get_by_id inside; the operation owns the client
    # delete, the env strip (row + workload), and the wiring clear.
    # IDEMPOTENT by contract: no wiring is a success with
    # `client_deleted: false`, never a 404 — a Terraform destroy of an
    # already-gone wiring must converge.
    action :disconnect_pocketid, :map do
      description("""
      Removes this instance's PocketID sign-in wiring: best-effort client delete, strip the recipe's env from the row and the running workload, then clear the wiring. Idempotent — an instance with no wiring answers success with client_deleted false.
      """)

      argument(:id, :uuid, allow_nil?: false, public?: true)

      run(fn input, %{actor: actor, authorize?: authorize?} ->
        case get_by_id(input.arguments.id, actor: actor, authorize?: authorize?) do
          {:ok, instance} ->
            case FluxVale.Infrastructure.disconnect_pocket_id(instance,
                   actor: actor,
                   authorize?: authorize?
                 ) do
              {:ok, %{client_deleted: deleted}} ->
                {:ok, %{instance_id: instance.id, client_deleted: deleted}}

              # The idempotent arm: nothing wired is already the
              # desired state (the Terraform destroy's convergence).
              {:error, :not_wired} ->
                {:ok, %{instance_id: instance.id, client_deleted: false}}

              {:error, reason} ->
                {:error, wiring_error(reason)}
            end

          {:error, _reason} = error ->
            error
        end
      end)
    end

    # #731 T3: the zero-downtime secret rotation over the wire. The
    # wiring row is loaded authorize?: false — the authorized
    # get_by_id above already fenced ownership, and the operation's
    # own guards cover the rest. A missing wiring is an honest
    # refusal, never an invented one.
    action :rotate_pocketid_secret, :struct do
      description("""
      Rotates this instance's PocketID client secret: a second active secret, the running workload carries it, then the old secret dies. Returns the wiring row with the new secret id. Rotation is the deployed-workload verb — a not-yet-deployed wiring re-ships at its next deploy.
      """)

      argument(:id, :uuid, allow_nil?: false, public?: true)
      constraints(instance_of: PocketIdWiring)

      run(fn input, %{actor: actor, authorize?: authorize?} ->
        case get_by_id(input.arguments.id, actor: actor, authorize?: authorize?) do
          {:ok, instance} ->
            rotate_wiring(instance, actor, authorize?)

          {:error, _reason} = error ->
            error
        end
      end)
    end

    update :perform_deploy do
      description("The :deploy trigger's body — see Operations.DeployInstance.")
      require_atomic?(false)
      accept([])

      # PR #267 review round 2: converge on the row's current truth —
      # never the StaleRecord cancel (see AdoptCurrentRow).
      change(AdoptCurrentRow)

      change(PerformDeploy)
    end

    update :perform_reconcile do
      description("The :reconcile_status trigger's body — see Operations.ReconcileInstance.")
      require_atomic?(false)
      accept([])

      change(PerformReconcile)
    end

    # #820: the repair's grace anchor — stamped by the pass that applied
    # the restart-shaped repair. No params, system-only: the reconciler
    # calls it authorize?: false like update_status.
    update :mark_reconcile_repair do
      description("System-only: stamp the repair grace anchor (#820, authorize?: false).")

      accept([])
      require_atomic?(false)

      change(fn changeset, _context ->
        Ash.Changeset.change_attribute(changeset, :reconcile_repaired_at, DateTime.utc_now())
      end)
    end

    # #820: the no-progress parking marker. Write-once-per-window is the
    # caller's predicate (ReconcileInstance); the trigger `where` skips
    # rows parked inside the window. Same system-only posture.
    update :park_reconcile do
      description("System-only: stamp the reconcile parking marker (#820, authorize?: false).")

      accept([])
      require_atomic?(false)

      change(fn changeset, _context ->
        Ash.Changeset.change_attribute(changeset, :reconcile_parked_at, DateTime.utc_now())
      end)
    end

    update :perform_settle do
      description("The :settle_usage trigger's body — see Instance.PerformSettle (#121).")
      require_atomic?(false)
      accept([])

      change(PerformSettle)
    end

    update :settle_anchors do
      description(
        "System-only: settlement's cursor writes (PerformSettle, under the wallet lock)."
      )

      accept([:storage_metering_since, :unbilled_running_usec])
      require_atomic?(false)
    end

    # #597 S4: the system env funnel (named for the general seam since
    # #731 T1 — the audit action name stops naming one integration).
    # Accepts nothing; the merged map arrives as the :env argument and
    # lands as one force_change — the op built it by merging ONLY its
    # own keys over the current env (user values preserved), so no
    # caller can route arbitrary env through here and the ride-along
    # posture is enforced at the write, not the form. The argument is
    # SENSITIVE: the map can carry the OIDC client secret, and
    # PaperTrail must store the REDACTED marker, never the values.
    update :merge_system_env do
      description("System-only: force-merge a system integration's env (authorize?: false).")

      accept([])
      argument(:env, :map, allow_nil?: false, sensitive?: true)
      require_atomic?(false)

      change(fn changeset, _context ->
        env = Ash.Changeset.get_argument(changeset, :env)
        Ash.Changeset.force_change_attribute(changeset, :env_vars, env)
      end)
    end

    update :perform_teardown do
      description("""
      The :teardown trigger's body — tears down K8s resources and
      hard-deletes the row on success; returns an error on K8s failure
      so Oban retries (see Operations.TeardownInstance).
      """)

      require_atomic?(false)
      accept([])

      change(PerformTeardown)
    end

    update :mark_deploy_error do
      description("Error handler for the :deploy trigger — unexpected job failures land :error.")
      require_atomic?(false)
      accept([])
      # ErrorDetail: the trail stores inputs verbatim (#645, ADR-0048),
      # and a caught exception struct cannot JSON-encode.
      argument(:error, FluxVale.Infrastructure.Types.ErrorDetail, allow_nil?: true)

      change(fn changeset, _context ->
        # The :error argument carries the Ash error class, but the normal
        # K8s path already wrote a detailed message — this handler only
        # fires on crashes that bypassed it.
        changeset
        |> Ash.Changeset.force_change_attribute(:status, :error)
        |> Ash.Changeset.force_change_attribute(:status_message, "Deploy job failed unexpectedly")
        |> Ash.Changeset.force_change_attribute(:failure_reason, :deploy_failed)
      end)

      # The crash-edge ENTRY to :error — the error-occupancy alert's
      # exact subject (a deploy job that died bypassing the funnel).
      change(StatusMarkers)
    end

    update :mark_teardown_error do
      description("""
      Error handler for the :teardown trigger — flips to :error once
      retries are exhausted so the failed delete is visible and retryable.
      Keeps the namespace so a retry can find the K8s resources.
      """)

      require_atomic?(false)
      accept([])
      # ErrorDetail, the :mark_deploy_error posture — the trail stores
      # inputs verbatim (#645, ADR-0048).
      argument(:error, FluxVale.Infrastructure.Types.ErrorDetail, allow_nil?: true)

      change(fn changeset, _context ->
        # Per-attempt reasons live in the Oban job's errors array (Oban
        # dashboards); the row needs only the retry hint.
        changeset
        |> Ash.Changeset.force_change_attribute(:status, :error)
        |> Ash.Changeset.force_change_attribute(
          :status_message,
          "Instance teardown failed; retry delete to attempt again"
        )
        |> Ash.Changeset.force_change_attribute(:failure_reason, :teardown_failed)
      end)

      # The crash-edge ENTRY to :error (the deploy handler's stance).
      change(StatusMarkers)
    end

    destroy :destroy do
      primary?(true)
    end
  end

  code_interface do
    domain(FluxVale.Infrastructure)

    define(:create)
    define(:update_status)
    define(:destroy)
    define(:get_by_id, args: [:id])
    define(:list_for_actor)
    define(:list_for_organization, args: [:organization_id])
    define(:list_for_organization_with_app, args: [:organization_id])
    define(:list_active_pocket_ids_for_organization, args: [:organization_id])
    define(:delete, args: [:id])
    define(:deploy)
    define(:stop)
    define(:start)
    define(:sleep)
    define(:touch)
    define(:set_always_on)
    define(:set_exposure)
    define(:resize)
    define(:grow_storage)
  end

  identities do
    identity(:unique_slug_per_cluster, [:slug, :cluster_id])
  end

  validations do
    # Derived fields (allow_nil? true above) get explicit presence here —
    # validations run after changes (v1 pattern, see attributes notes).
    validate(present(:organization_id), on: :create, message: "is required")

    validate(present(:cluster_id), on: :create, message: "is required")

    validate(present(:image), on: :create, message: "is required")

    validate(present(:port), on: :create, message: "is required")

    validate(present(:healthcheck_path), on: :create, message: "is required")

    validate(present(:cpu_cores), on: :create, message: "is required")

    validate(present(:memory_mb), on: :create, message: "is required")

    validate(present(:storage_gb), on: :create, message: "is required")

    validate(
      match(:slug, ~r/^[a-z0-9][a-z0-9-]*[a-z0-9]$/),
      on: :create,
      message: "must contain only lowercase alphanumeric characters and hyphens"
    )

    validate(string_length(:status_message, max: 500), where: [present(:status_message)])

    validate({ValidateEnvVars, []}, on: :create)

    validate(
      compare(:port, greater_than_or_equal_to: 1, less_than_or_equal_to: 65_535),
      on: :create,
      message: "must be a valid port number (1-65535)"
    )
  end

  # The set_exposure cluster gate (#265): only a namespace the platform
  # still owns gets a synchronous cluster apply. Never-deployed rows
  # (nil namespace) and :lost ones (namespace gone — re-deploy applies
  # the row's posture on a fresh namespace) are attribute-only writes;
  # :deleting is teardown's, not the toggle's.
  defp cluster_managed?(%{namespace: nil}), do: false

  defp cluster_managed?(%{status: status}) when status in [:lost, :deleting], do: false

  defp cluster_managed?(_instance), do: true

  # The restart guard's refusal copy (#998): name the state and the
  # right verb, so the flash points at the affordance that works.
  defp restart_refusal(:sleeping),
    do: "cannot restart instance in sleeping state (the app is scaled to zero, wake it first)"

  defp restart_refusal(:stopped),
    do: "cannot restart instance in stopped state (starting it is the restart, start it first)"

  defp restart_refusal(:deleting),
    do: "cannot restart instance in deleting state (the instance is being torn down)"

  defp restart_refusal(status) when status in [:pending, :error, :lost],
    do: "cannot restart instance in #{status} state (deploy it first)"

  defp restart_refusal(status),
    do: "cannot restart instance in #{status} state (retry when it settles)"

  # The exposure flip's post-commit re-tell (the lane's ruling):
  # best-effort, warn-only — this hook runs after the toggle committed
  # and returns its result to no one, so a sync failure is logged and
  # never fails the toggle; the next event or a redeploy converges.
  defp retell_url_env(instance) do
    require Logger

    case SyncInstanceUrlEnv.call(instance) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Exposure toggle: the URL-env sync failed for instance #{instance.id}: " <>
            inspect(reason)
        )

        :ok
    end
  end

  # --- the API backup verbs' helpers (#360) ---------------------------

  # The operations' guard atoms carry no message of their own; give them
  # the panel's plain words. Anything else (an Ash error, a K8s error)
  # passes through untouched — the :delete action's stance.
  @backup_refusals %{
    no_settings: "backups are not configured for this instance",
    backups_disabled: "backups are paused. Resume them first",
    not_deployed: "backups can be used once the app has finished setting up",
    run_in_flight: "a backup or restore is already running. Try again shortly",
    nothing_to_restore: "there is no finished backup to restore yet",
    not_restorable: "the app is busy right now. Try again in a moment",
    not_latest_backup: "is not the latest successful backup. Restore targets the latest one",
    wallet_unfunded: "top up to run a backup. Keep a positive wallet balance"
  }

  defp backup_error(reason) when is_atom(reason) do
    message = Map.get(@backup_refusals, reason, "backup refused: #{reason}")

    InvalidArgument.exception(message: message)
  end

  defp backup_error(reason), do: reason

  # --- the wiring verb's helpers (#597 S4) -----------------------------

  # The rotation's tail: load the active wiring (authorize?: false —
  # the authorized get_by_id already fenced ownership) and rotate. No
  # wiring is an honest refusal, never an invented row.
  defp rotate_wiring(instance, actor, authorize?) do
    case PocketIdWiring.get_by_instance(instance.id, authorize?: false) do
      {:ok, wiring} ->
        case FluxVale.Infrastructure.rotate_pocket_id_secret(wiring,
               actor: actor,
               authorize?: authorize?
             ) do
          {:ok, rotated} -> {:ok, rotated}
          {:error, reason} -> {:error, wiring_error(reason)}
        end

      {:error, _none} ->
        {:error, wiring_error(:not_wired)}
    end
  end

  # The operation's guard atoms carry no message of their own; give
  # them the panel's plain words. Anything else (an Ash error, a
  # refused mint's status map) passes through untouched — the
  # :delete action's stance.
  @wiring_refusals %{
    flag_disabled: "Pocket ID sign-in wiring is turned off right now",
    not_wired: "this app has no Pocket ID sign-in wiring",
    not_deployed: "this app is not deployed right now — deploy it first, then rotate the secret",
    missing: "this app's live environment is gone — redeploy it to repair",
    pocket_id_gone:
      "the Pocket ID this app was wired to is gone — clear the wiring, then wire a new one",
    instance_running:
      "this app is already deployed — wiring sign-in lands with the instance page's Pocket ID card instead",
    instance_deleting: "this app is being deleted — there is nothing to wire",
    recipe_missing: "this app version has no automatic sign-in wiring recipe",
    recipe_not_env: "this app configures sign-in in its own settings, not automatically",
    no_callback_path: "this app version declares no OIDC callback path",
    no_instance_url: "this app has no live address to point the sign-in callback at",
    pocket_id_not_found: "no Pocket ID instance with that id",
    forbidden: "that Pocket ID belongs to another organization",
    not_public: "that Pocket ID is private and cannot serve sign-in",
    no_custody:
      "FluxVale holds no admin key for that Pocket ID — its owner pastes one once, on the Pocket ID's instance page",
    unreachable:
      "the Pocket ID did not answer (it may be waking) — retry in a moment, or deploy without sign-in",
    no_issuer: "the Pocket ID answered but published no issuer — check its APP_URL",
    key_rejected:
      "the held Pocket ID key was rejected — re-paste it on the Pocket ID's instance page",
    key_forbidden: "the held Pocket ID key may not manage clients — paste an admin's key instead",
    no_created_secret:
      "the Pocket ID created the client but returned no secret — check its client-secret settings, then retry",
    instance_unclaimed:
      "this app needs one first open that sets its password before sign-in can be wired",
    claim_probe_failed:
      "this app did not answer the setup check — make sure it is running, then retry",
    no_api_key: "the held Pocket ID key is gone — re-paste it on the Pocket ID's instance page",
    api_key_malformed:
      "the held Pocket ID key is unreadable — re-paste it on the Pocket ID's instance page"
  }

  # The operation refusals' wire copy. Public (@doc false) so the
  # action's race-window arms are exercisable without staging a real
  # concurrent deploy; the actions are the only production callers.
  @doc false
  @spec wiring_error(term()) :: term()
  # coveralls-ignore-start - the race-window class (#86): the action's
  # dispatch read and `ConnectPocketId.call/3`'s re-read can disagree
  # when a deploy lands mid-call — the op's guard names the status the
  # locked re-read saw. ExUnit cannot stage the window deterministically.
  def wiring_error({:instance_running, _status}) do
    InvalidArgument.exception(message: Map.get(@wiring_refusals, :instance_running))
  end

  # coveralls-ignore-stop

  # The retrofit's inverse race (the same #86 window, opposite
  # direction): the dispatch read a deployed row, the op's re-read saw
  # a pre-deploy one.
  def wiring_error({:instance_not_deployed, status}) do
    InvalidArgument.exception(
      message: "this app is not deployed right now (#{status}) — retry once it settles"
    )
  end

  # The busy statuses' refusal (the T1 stance) — dispatch answers
  # before an operation could race the in-flight rollout.
  def wiring_error({:instance_busy, status}) do
    InvalidArgument.exception(message: "this app is busy (#{status}) — retry when it settles")
  end

  def wiring_error(reason) when is_atom(reason) do
    message = Map.get(@wiring_refusals, reason, "sign-in wiring refused: #{reason}")

    InvalidArgument.exception(message: message)
  end

  # A refused mint carries the raw status map; the wire answer needs
  # only the status (the body snippet stays in the logs, the ApiClient
  # already wrote it).
  def wiring_error(%{status: status}) do
    InvalidArgument.exception(message: "the Pocket ID refused the client (#{status})")
  end

  # Any cluster leg of the wiring (the held key read, the Secret
  # upsert/restart on connect/disconnect/rotate) can hand back the K8s
  # client's own error struct: one copy that is true for all three,
  # never the old key-read-only claim.
  def wiring_error(%FluxVale.Clients.K8s.Error{}) do
    InvalidArgument.exception(
      message: "a cluster operation for the sign-in wiring failed — retry in a moment"
    )
  end

  # coveralls-ignore-start - the Ash-error passthrough's producers
  # are unstagedable by design: a concurrent double-wire losing the
  # wiring identity's unique index (race window, #86's documented
  # class) and the custody's instance vanishing mid-call (use_pocket
  # _id_key's own defensive arm — the FK cascade makes ExUnit unable
  # to stage it). Every stageable error shape carries its own clause
  # above.
  def wiring_error(reason), do: reason

  # coveralls-ignore-stop

  # The status write commits before the job insert (separate writes), so
  # a raising insert would strand the row in :deleting with no job — and
  # the :deleting guard above would block every retry. Revert to :error
  # (allowed from any state) and fail the action instead: the user's
  # retry re-enters cleanly.
  defp enqueue_teardown!(deleting) do
    AshOban.run_trigger(deleting, :teardown)
    {:ok, deleting}
  rescue
    # coveralls-ignore-start - defensive: Oban.insert! raises only on a
    # DB failure between the two writes; ExUnit cannot kill the DB.
    exception ->
      require Logger

      Logger.error(
        "Instance #{deleting.id} teardown enqueue failed: #{Exception.message(exception)}"
      )

      InstanceK8s.update_status(
        deleting,
        :error,
        "Delete failed to enqueue; retry delete",
        :teardown_failed
      )

      # coveralls-ignore-stop
  end

  @doc """
  One source for the trigger fragment and the reconciler park predicate (#820).
  """
  @spec reconcile_park_window_seconds() :: pos_integer()
  def reconcile_park_window_seconds, do: @reconcile_park_window_seconds

  calculations do
    # #765: the default public URL the agent handoff reads back. The
    # detail projection carries it; custom hostnames are additions.
    calculate :url, :string, FluxVale.Infrastructure.Instance.Url do
      public?(true)
    end
  end
end
