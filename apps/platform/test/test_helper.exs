# The test-env machinery below (Mimic copies, SQL sandbox) exists only
# under :test deps/config. Guarded on Mix.env() so the release-mode
# gate proof can run — `MIX_ENV=prod mix test
# test/flux_vale_web/admin_gate_test.exs` (#288) boots the prod-shaped
# app (throwaway DATABASE_URL, SECRET_KEY_BASE, TOKEN_SIGNING_SECRET,
# PLATFORM_ENV) and exercises /admin's default-denied + open arms
# against the router every release compiles. That file avoids
# test/support and the DB for exactly this reason.
if Mix.env() == :test do
  # Kubereq is Mimic-copied before ExUnit starts: resource-module tests stub
  # its API calls (v1's canonical pattern — shape assertions, no cluster)
  Mimic.copy(Kubereq)
  Mimic.copy(FluxVale.Identity)
  Mimic.copy(FluxVale.Billing)
  # The S3 crash-between-writes tests (#829) stub the decline writes to
  # fault the exact write: the Topup resource's mark_failed rides the
  # status-filtered bulk form, so the stub lands on Ash.bulk_update
  # (selective by action name); Topup's own code interface is copied
  # for the attach-failure and raced-settle preconditions.
  Mimic.copy(FluxVale.Billing.Topup)
  Mimic.copy(Ash)
  # The S4 sweep's lock-boundary proof: WalletLock is copied so the
  # boundary test can record each acquisition (and that no provider
  # call ever ran inside its transaction).
  Mimic.copy(FluxVale.Billing.WalletLock)
  # The top-up outcome mail (#377): the mail layer is stubbed where
  # the delivery process isn't the test's own (the LiveView reconcile)
  # or the failure arm is asserted.
  Mimic.copy(FluxVale.Mailer)
  # 967: the sign-in gate — call-site suites stub verify/1; its own suite stubs Req beneath it
  Mimic.copy(FluxValeWeb.Turnstile)
  # The org-context top-up suite (#408) stubs the provider seam (the
  # Tailscale stance) so its LiveView tests stay async. The seam is
  # Polar, the config default since the #377 flip. The personal
  # wizard suite's Req-level stubs ride the :hitpay app-env block and
  # keep async: false there.
  Mimic.copy(FluxVale.Billing.Providers.Polar)
  # HitPay adapter tests stub Req the same way (v1's Dodo pattern: the
  # client translates HTTP/network failures; tests assert the atoms)
  Mimic.copy(Req)
  # Instance lifecycle (#73): ops tests stub the resource modules and the
  # kubeconfig resolution; :k8s-tagged integration tests stay excluded
  # unless run explicitly against the local Tilt stack
  # (`mix test --only k8s`, see instance_integration_test.exs).
  Mimic.copy(FluxVale.Clients.K8s)
  Mimic.copy(FluxVale.Clients.K8s.Resources.Namespace)
  Mimic.copy(FluxVale.Clients.K8s.Resources.Deployment)
  Mimic.copy(FluxVale.Clients.K8s.Resources.Service)
  Mimic.copy(FluxVale.Clients.K8s.Resources.Ingress)
  Mimic.copy(FluxVale.Clients.K8s.Resources.Middleware)
  Mimic.copy(FluxVale.Clients.K8s.Resources.Secret)
  Mimic.copy(FluxVale.Clients.K8s.Resources.PersistentVolumeClaim)
  Mimic.copy(FluxVale.Clients.K8s.Resources.ResourceQuota)
  Mimic.copy(FluxVale.Clients.K8s.Resources.NetworkPolicy)
  Mimic.copy(FluxVale.Clients.K8s.Resources.RoleBinding)
  Mimic.copy(FluxVale.Clients.K8s.Resources.BackupJob)
  Mimic.copy(FluxVale.Clients.K8s.Resources.RestoreJob)
  # #493: the resize's capability probe stubs the StorageClass read
  Mimic.copy(FluxVale.Clients.K8s.Resources.StorageClass)
  # #493 Finding A: the resize's 0→N crossing on a file-access app
  # re-lands the edge arms via the shared seam
  Mimic.copy(FluxVale.Infrastructure.Operations.EdgeRoutes)
  Mimic.copy(FluxVale.Infrastructure.Operations.ClaimUnclaimedDomains)
  # The restore operation's status funnel: tests force the :restoring write
  # to fail (the row-settling arm) without a hand-edited state machine.
  Mimic.copy(FluxVale.Infrastructure.Operations.InstanceK8s)
  # #776: recovery repairs an error row's saved env before promoting
  Mimic.copy(FluxVale.Infrastructure.Operations.InstanceEnvSecret)
  # The address lane's event hooks: the events' tests stub the
  # sync at the seam (the sync's own suite runs the real module), and
  # the enumeration hooks' tests may shrink the serving population via
  # the one serving_instances selector.
  Mimic.copy(FluxVale.Infrastructure.Operations.SyncInstanceUrlEnv)
  Mimic.copy(FluxVale.Infrastructure.Operations.VerifyAccessDomains)
  # The public mint's vanished-row arm (the address lane's P3): a test
  # stages teardown winning between the guard read and the locked
  # re-read — the mint seam is where the destroy lands. The remove's
  # delta-review fix (D1) stages the same window at the guard-read
  # seam: the stale :private snapshot the racing toggle moved, and the
  # instance teardown cascade-won.
  Mimic.copy(FluxVale.Infrastructure.InstanceHostname)
  Mimic.copy(FluxVale.Infrastructure.Instance)
  # #238: the deploy's RBAC-propagation wait probes SelfSubjectAccessReview
  Mimic.copy(FluxVale.Clients.K8s.SelfAccessReview)
  # ADR-0040 S3: a test must be able to force the gateway row's system
  # funnel writes (:set_api_token_ref / :update_claims) to fail at the
  # seam (the AccessDomain copy's reason).
  Mimic.copy(FluxVale.Infrastructure.AccessGateway)
  # #268 (ADR-0039): the access provider boundary. Operation tests stub the
  # provider (and keep the cluster out of the DB suite); provider tests stub
  # the K8s resource modules beneath it.
  Mimic.copy(FluxVale.Infrastructure.AccessProviders.Tailscale)
  # ADR-0040 S3: the claiming tests exercise the REAL provider against a
  # stubbed API client (the HitPay Req-stub stance one level down).
  Mimic.copy(FluxVale.Infrastructure.AccessProviders.Tailscale.ApiClient)
  # The attach race (P3-3): a test must be able to make `create_route` lose
  # the unique index while another attempt's row is committed.
  Mimic.copy(FluxVale.Infrastructure.AccessRoute)
  Mimic.copy(FluxVale.Infrastructure.AccessProvider)
  # #597 S2: the PocketID custody seam. Operation tests stub the API
  # client (the Tailscale ApiClient stance); the client's own suite
  # stubs Req. The custody resource is copied for the revoke
  # convergence test's forced row-destroy failure (the AccessRoute
  # stance).
  Mimic.copy(FluxVale.Infrastructure.PocketId.ApiClient)
  Mimic.copy(FluxVale.Infrastructure.PocketIdCustody)
  # #938: the claim guard's probe seam — the connect tests stub the
  # probe (its own suite stubs Req beneath it, the ApiClient stance).
  Mimic.copy(FluxVale.Infrastructure.Operations.ProbeInstanceClaim)
  # #731 T1: the env action's wiring read must fail closed on a
  # non-NotFound error — a test forces that read failure at the seam.
  Mimic.copy(FluxVale.Infrastructure.PocketIdWiring)
  # The verify pass's failure tally (review round 1): a test must be able
  # to force a transition-write failure at the AccessDomain seam.
  Mimic.copy(FluxVale.Infrastructure.AccessDomain)
  # #250 S4: the request form's unexpected-failure arm ({:error, :boom})
  # has no real action shape a test can stage — the create seam answers
  # it without a backdoor.
  Mimic.copy(FluxVale.Infrastructure.StorageRequest)
  # ADR-0040 S4: the resolution plane. Flip-operation tests stub the
  # renderer's call (asserting the after-commit hook); the renderer's
  # own tests stub the cluster reads (pods) and the ConfigMap write.
  Mimic.copy(FluxVale.Infrastructure.Operations.RenderAccessDNS)
  Mimic.copy(FluxVale.Clients.K8s.Resources.Pod)
  Mimic.copy(FluxVale.Clients.K8s.Resources.ConfigMap)
  # S1b of the PostHog split (ADR-0049): the product-event seam.
  # Operation tests expect the capture at the seam (args-in asserts);
  # the facade's own suite runs the real module against the SDK's
  # test_mode tree.
  Mimic.copy(FluxVale.Analytics)

  Ecto.Adapters.SQL.Sandbox.mode(FluxVale.Repo, :manual)

  # Boot-time snapshots (the pristine-env seam): taken after all
  # config is merged but BEFORE ExUnit starts — no async test is
  # running yet, so nothing has mutated the app env. Blocks listed
  # here are the ones a shipped-config invariant certifies; runtime
  # readers keep reading the live env.
  FluxVale.TestSupport.PristineEnv.capture(:backups)
end

ExUnit.start(exclude: [k8s: true])
