# Deployment

Status: Accepted (see [adr/](adr/) — ADRs [00011](adr/00011-simultaneous-deploy-post-deploy-smoke.md), [00013](adr/00013-additive-migrations.md)–[00015](adr/00015-no-auto-remediation.md)).

## Pipeline

```text
merge to main (app repo)
   ▼
Matrix green gate: every CI lane (platform, CLI, MCP, e2e, docs)
is green or path-skipped — a red or timed-out lane holds the deploy
   │
   ▼
CI job 1: build OTP release → image → push ghcr.io/fluxvale/fluxvale:sha-<sha>
   │
   ▼
Flux image automation (fleet repo): bumps staging AND prod manifests (1–5 min)
   │
   ▼
Rolling update: init containers run migrations (advisory-locked) then
bring-up seeds + the cluster row (`bin/seed`, `bin/ensure-cluster` —
[ADR-0033](adr/00033-auto-seed-on-deploy.md)) → readiness
probe (health + DB + boot invariants) gates traffic → old pods drain
   │
   ▼
CI job 2: watch-deploy — poll https://staging.fluxvale.com/health and
https://fluxvale.com/health until version == sha-<sha> in BOTH environments
(the gate must not assert a stale roll — Flux can
reconcile the envs at different times)  (verifies the whole
chain: DNS → Cloudflare → Traefik → pod; zero cluster credentials in CI)
   │
   ▼
CI job 3: readiness gate (#556) — sha-pinned, deterministic:
    both envs must serve THIS merge's /health version with HTTP 200
    inside a bounded window. No behavioral suite, no retry, no
    flake surface.
    │
    ▼
green → done (deploy verified reachable and current)
red (timeout: the new version never came up)  → alert (email — routing is email-only for now, phone push
        deferred per observability.md; the failing run's URL rides the
        red check) + red main. A human reverts (ADR-0015) — no
        auto-revert machinery anymore (#556 removed it: nothing
        behavioral is deployed to blame, and the false-revert class is
        gone structurally). The scheduled smoke (30-min cadence, does
        not gate) is the primary regression net for boots-fine-but-
        misbehaves.
```

Merge-to-verified ≈ 30–60 minutes — the matrix-green gate waits for
the slowest lane (E2E) before job 1 starts, then job 2's watch poll
dominates (Flux bump + rollout). Readiness probes self-contain boot-broken
deploys (new pod never goes ready → old pods keep serving); the gate
catches a never-current version; the scheduled smoke catches
boots-fine-but-misbehaves.

Health routes (issue #4): `GET /health` → `{status, version}`, version
= build SHA — liveness, deliberately dependency-free (a liveness
failure restarts the pod). `GET /health/ready` — readiness: health +
DB connectivity + boot invariants (#175), 503 `unhealthy` on failure;
the probe that gates traffic.

### What triggers a deploy (#868)

Two readings, OR-ed, on any main trigger — a push, or the reconcile
dispatch below:

1. **Per-trigger**: this push touched platform paths (the `platform`
   filter in `ci.yml`). The only reading on PRs.
2. **Since-deploy**: main carries a platform change no env serves yet.
   The diff from the **deployed watermark** — the newest sha either
   env's `/health` reports, resolved by `scripts/deploy-watermark.sh` —
   to HEAD touches platform paths.

The chain then runs only once the whole matrix is green: the
`matrix-green` job in `ci.yml` fails on any red or timed-out lane and
`deploy-image` needs it — a flaky leg holds the deploy until it greens
on a re-dispatch. Path-skipped lanes pass, so a platform-only change
still ships without waiting for lanes its diff never fired.

The second reading makes a lost deploy self-healing on the next
trigger. The workflow's concurrency group cancels an in-flight main run
when the next push lands, and a cancelled platform run used to stay
unshipped until the next platform push whenever the superseding run had
no platform diff of its own — four times between Nov 15 and Nov 23, once
for 34 hours, noticed only by version currency. A push with nothing
pending still skips the image build: resolving the watermark is two
public GETs plus a diff.

At push time the deploy job re-resolves the watermark and refuses to
push when an env serves a sha newer than the run's own (#913) — the
re-run-of-an-old-cancelled-run case, which would roll both envs back.
The refusal names the reconcile dispatch below as the remedy.

### Oracle auth: PAT for Bruno, TestInbox for Playwright

Human flows (email-code login) live on the LiveView channel, not
public HTTP — only the deliberate machine surface
([ADR-0019](adr/00019-machine-first-api-cli-mcp.md)) exposes
endpoints. So the oracles authenticate differently:

- **Bruno** (`apps/smoke/`): pre-provisioned smoke PAT per env — minted
  at bring-up through the code interface (release rpc, operator path;
  neither the promotable seed nor AshAdmin — see #99), GitHub secret,
  rotated on its 1-yr schedule (re-mint, update the secret, revoke the
  old) — proves PAT validation and policies on authed reads; no inbox
  dependency, no rate-limit interplay; cheap HTTP at the 30–60 min
  cadence. One PAT per env: each env has its own signing secret and
  token store, so no single token validates on both.
- **Playwright** owns the human flows: drives the real login form,
  fetches the code via the **TestInbox helper** (Swoosh-local JSON
  endpoint on staging/local/review envs — admin-gated; Postmark
  Messages API on prod), submits, observes logged-in state. The
  email-code flow is exercised by the nightly Playwright suite — on
  the local k3d stack; against staging, the scheduled Bruno auth-gate
  check covers sign-in surface only since #556 retired the per-merge
  Playwright leg. The smoke account keeps a throttle exemption/dedicated
  bucket on the send-code endpoint so suite passes
  don't trip their own rate limit.
- **CLI login follows the PAT model** (gh-style): create a PAT in the
  web UI, paste into the CLI — no email-code-over-API endpoints.

### Break-glass sign-in (`bin/owner-signin`, #165)

Prod cannot deliver mail yet (`Swoosh.Adapters.Local`), so a requested
code dies in the pod's memory and no human can sign in on fluxvale.com.
Until a prod mailer lands, the operator prints one code on their own
terminal:

```sh
kubectl exec -n <namespace> deploy/fluxvale-platform -c platform -- /app/bin/owner-signin
```

The gate is `OWNER_EMAIL` when set, else the environment's **single
platform admin** (zero or several raises — set `OWNER_EMAIL`). Nothing
else can request a code: no route, nothing seeded, no argv. The code
expires in 10 minutes, one send per address per 60 seconds, and the task
prints it to stdout — never to the pod log. It runs through
`eval` (no supervision tree, so the AccessRule cache is read
straight-through); the AccessRule gate itself still applies.

Invites are pre-provisioned accounts (#502): `bin/invite <address>`
creates the account and prints the one-time accept link on the
operator's terminal (until the prod mailer is configured the email
cannot leave the box, so the terminal is the delivery channel, the
owner-signin posture). When the admin dashboard lands (#501) its invite
button sends the link by mail instead. The link activates the account
and signs the invitee in. Team-domain addresses (`@fluxvale.com`) need
no invite. For the environment's owner specifically, `bin/owner-signin`
also prints the accept link instead of a code.

### Scheduled monitoring (three layers)

1. **Availability — Grafana Synthetics** (day one, Cloud free tier):
   `/health` + DNS checks on prod and staging, 2–3 probe regions,
   minutes-level cadence. Multi-region vantage catches
   Cloudflare/DNS/cert problems a single CI runner can't; alerts ride
   the same Grafana pipeline.
2. **Correctness — scheduled Bruno** (30 min cron,
   `smoke.yml`): deep, authenticated business flows against both envs —
   the collection #556's readiness gate no longer runs per-merge,
   changed in the same PR as
   the API. GitHub's cron being best-effort is fine now that
   availability is Synthetics' job. Failures post a Grafana annotation
   carrying the run URL and write **no heartbeat**.
   **Heartbeat**: on full success — and only then — the run
   remote-writes `fluxvale_smoke_heartbeat_count` to the hosted Prom
   (value = run number). Absence is the failure signal: a dead-man's
   switch alert (`absent_over_time`, 45m window — tolerates the cron's
   best-effort jitter at 30-min cadence, one fully-missed run pages)
   fires on staleness. Scheduled failures ride that page — no revert
   PR, there's no deploy to blame (a scheduled failure with nothing
   deployed is an environment problem, not a code one).
3. **Version currency — same cron** (#242): each env's `/health`
   version must equal the newest platform-carrying sha on main, or
   trail it by under 2h (the pipeline is 30–60 min end to end; the
   grace covers cron jitter and a slow build). Availability checks
   pass on old pods forever — this is the layer that notices a deploy
   that never shipped (stuck rollout, skipped deploy jobs, a sha
   stranded by a history rewrite). Reds ride the smoke's page (no
   heartbeat) and annotation; the drill knob is the workflow's
   `grace_hours` dispatch input — 0 reds while any platform commit
   awaits deploy, so drill during a merge→deploy window.

### Fleet env contract (required envs)

The boot-guard envs a fleet overlay must carry are declared in
[`apps/platform/required-envs.txt`](../apps/platform/required-envs.txt)
— one name per line, each one a raises-without in
`config/runtime.exs`. The fleet repo's CI fetches the file from main
and asserts its overlays carry every name, so the next
`PLATFORM_ENV`-class omission (#196/#213) fails a check instead of
crash-looping in prod;
`apps/platform/test/flux_vale/required_envs_test.exs` pins the list
from both directions so it can't rot.

## Bring-up: Cluster row + instance slugs

An instance create needs **exactly one** Cluster row (`ResolveCluster`
refuses zero or many). The row is created on every deploy by the
`seed` init container's `bin/ensure-cluster` step, named by the env's
`CLUSTER_NAME` (prod `nuremberg-01`, staging `local`;
[ADR-0033](adr/00033-auto-seed-on-deploy.md)) — get-or-create, never
converge: an admin-set `kubeconfig_ref` is deliberate drift the task
must not revert. A re-run under a different name raises instead of
adding a second row. Post-bring-up CRUD stays AshAdmin
([ADR-0027](adr/00027-admin-surface-ashadmin.md)); the operator path
still exists for manual re-runs:

```sh
kubectl exec -n <namespace> deploy/fluxvale-platform -c platform -- \
  env CLUSTER_NAME=nuremberg-01 /app/bin/ensure-cluster
```

`kubeconfig_ref` stays NULL — the in-cluster service-account sentinel
([ADR-0006](adr/00006-single-cluster-multi-region-ready.md) Am. 2). The
task is get-or-create and never converges: an admin-set ref is
deliberate drift it must not revert.

Instance slugs (`<slug>.fluxvale.app`) are unique per cluster only, and
the deployed envs share the `*.fluxvale.app` wildcard — one cert, one
TLSStore — so the DB can't prevent a cross-env label collision. The
policy is an env-scoped prefix: prod (no `INSTANCES_SLUG_PREFIX`) mints
bare `adjective-noun-####` labels; staging sets `INSTANCES_SLUG_PREFIX=stg`
(labels `stg-<slug>`) and can never take a prod label.

Instance namespaces carry the same env scoping (#196, the Oct-21
incident: prod's orphan sweep deleted staging's running instance on
the shared cluster — [ADR-00010](adr/00010-staging-namespace-flag-gated.md)). Deploy stamps
`fluxvale.io/platform-env=$PLATFORM_ENV` on every instance namespace;
the orphan sweep deletes only namespaces carrying its own value, so
foreign-env and unlabeled namespaces are never anyone's sweep to
delete. **Ordering prerequisite**: the fleet overlays must set
`PLATFORM_ENV` (staging/production) in the same deploy — the app
refuses to boot in :prod without it, because two envs defaulting to
the same value would re-open the cross-env deletion. Namespaces
deployed before the label existed are unlabeled — each env claims its
own once with `bin/label-instance-namespaces` (idempotent,
row-backed namespaces only), after PLATFORM_ENV is set:

```sh
kubectl exec -n <namespace> deploy/fluxvale-platform -c platform -- \
  /app/bin/label-instance-namespaces
```

## Bring-up seeds

`bin/seed` runs on every deploy (the fleet's `seed` init container,
after `migrate` — [ADR-0033](adr/00033-auto-seed-on-deploy.md); dev
`mix setup` and a manual `kubectl exec … bin/seed` run the same
`FluxVale.Seeds.seed/0`) and converges bring-up data: platform admin
(+ its personal org), prices, tax rates, catalog. Idempotent — a
re-run changes nothing except reverting admin edits to the shipped
YAML rows (edit the YAML, not the row). Demo feedback-board content
(#412) is gated: every non-production runtime seeds it by construction
(dev by config, staging/review/local via the `PLATFORM_ENV` rule in
runtime.exs), production never does — no env var can flip it. The
board is hidden behind the #980 redirects
([ADR-0055](adr/00055-feedback-github-discussions.md)), so nobody can
reach it to post and it stays empty everywhere. The demo seed stays
until the post-launch cleanup that removes the board's code.

Readiness backstops the seed: `/health/ready` fails 503 with an error
log naming any missing invariant (pricing, catalog, exactly one
cluster) — a half-seeded env never serves traffic "healthy".

The seed also heals the bootstrap admin's missing personal org: org
provisioning (#119) rides the User `create` action, so accounts created
before it have no org and can neither deploy nor top up. Any **other**
legacy account is an operator remedy, never seed data (same posture as
other operator-entered rows): heal it through the release rpc —

```sh
/app/bin/flux_vale eval 'FluxVale.Accounts.provision_personal_org(FluxVale.Identity.User.get_by_email!("user@example.com", authorize?: false))'
```

Idempotent — a second call adds nothing, and the welcome grant rides
the org create exactly once.

Note: #287 retired the straggler shapes this section once described —
usernames are NOT NULL from birth (JIT signups and invites both derive
one), addresses live only in `user_emails`, and the
`:username_missing` refusal is no longer producible. An org-less
account here means pre-#119 data the wipe doctrine absorbed.

## Feature flags

Staging/prod divergence is feature flags only — a `FeatureFlag` Ash
resource (key, enabled, optional rollout %) administered via
**AshAdmin** ([ADR-0027](adr/00027-admin-surface-ashadmin.md); the
curated view is deferred until generated CRUD annoys), separate
values per environment via separate databases. Flags are seeded
create-only at bring-up (`Seeds.seed_feature_flags!/0`, #597 S6)
and administered via AshAdmin thereafter; the seed never converges
an existing row. Flags gate *features*, never schema. Delete flags
on a schedule.

## Polar payments (top-ups)

Polar ([ADR-0029](adr/00029-payments-adapter-selfmor.md) Am. 6) is the
second provider behind the `PaymentProvider` adapter. HitPay stays
configured; the active provider is a config flip, so this section is
the payments runbook — provisioning, verification, cutover, rollback.

### Environment variables

1Password → env → `runtime.exs`, never committed
([ADR-0021](adr/00021-secrets-bws-operator.md) Am. 3). Optional at
boot — unset in dev/test, the adapter answers
`{:error, :missing_config}`:

- `POLAR_ACCESS_TOKEN` — org access token (scopes: products,
  checkouts, webhooks — read+write)
- `POLAR_WEBHOOK_SECRET` — webhook endpoint signing secret
- `POLAR_SERVER` — `sandbox` \| `production`: separate Polar
  environments with separate tokens (default `sandbox`)
- `POLAR_PRODUCT_ID` — the top-up product's UUID
- `POLAR_ALLOW_DISCOUNT_CODES` — enables buyer-entered discount codes;
  off by default: the credit maps the pre-discount subtotal, so a
  discounted charge would still credit the full gross

Both secrets are minted in the Polar dashboard, stored in 1Password by
the owner, never printed.

The Polar client pins `Polar-Version: 2026-10` on every request
([ADR-0029](adr/00029-payments-adapter-selfmor.md) Am. 8). The webhook
endpoints' `api_version` in the Polar dashboards must stay on the same
version — Polar's quarterly releases remove the two-versions-back
version, so the pin is revisited each quarter (2026-10 goes at the
April 2027 release).

### Provisioning (API, needs the token)

Collection endpoints take a trailing slash — `GET
https://api.polar.sh/v1/products/?limit=1` to inspect; a bare path
gets a 307.

1. Create the one-time **"FluxVale Credits"** product with a custom
   USD price (`minimum_amount: 100`, `tax_behavior: inclusive` —
   Am. 6's gross mapping depends on it); record its UUID as
   `POLAR_PRODUCT_ID`.
2. Create the webhook endpoint: `POST /v1/webhooks/endpoints` with
   `url: https://staging.fluxvale.com/webhooks/polar`,
   `format: "raw"`, `api_version: "2026-10"`, events
   `["order.paid", "customer.state_changed"]`. The response's `secret`
   is `POLAR_WEBHOOK_SECRET` — to 1Password, never pasted.

Never pass `organization_id` — the org token is org-scoped; Polar
answers 422. Sandbox: the same calls against
`https://sandbox-api.polar.sh` with a sandbox-minted token.

### Network: webhook delivery IPs

Allowlist Polar's delivery IPs (verified from Polar's docs 2026-11-03
— re-check at cutover):

- production: `3.134.238.10`, `3.129.111.220`, `52.15.118.168`,
  `3.134.178.243`, `74.220.50.0/24`, `74.220.58.0/24`
- sandbox: same list, `18.117.215.101` in place of `3.134.178.243`

### No-real-charge e2e (gates the flip)

Set `POLAR_ALLOW_DISCOUNT_CODES=true` on staging for the run, unset it
after. Create a 100%-off discount code (once, or reuse), then run a
staging top-up through Polar's hosted checkout with the code. Pass =
the `order.paid` delivery is 200, the top-up row completes, the wallet
credits the net. The credit at 100% off is correct, not a bug: the
guard maps `subtotal_amount` (pre-discount), per
[ADR-0029](adr/00029-payments-adapter-selfmor.md) Am. 6 —
`total_amount` would be 0. If Polar turns out not to apply codes to
custom prices, the fallback is the sandbox test card 4242 — sandbox
charges aren't real by construction.

### Cutover (gated on the e2e above)

Flip `payments_provider` to `FluxVale.Billing.Providers.Polar`
(config commit), set the production env vars, redeploy. The flip PR is
open and held for the review gate: it merges when Polar's production
account review passes. `PAYMENTS_PROVIDER=polar` is how staging runs
the e2e ahead of this flip (production flips by config commit; the
dial left unset keeps whatever config.exs says).
`POLAR_ALLOW_DISCOUNT_CODES` stays unset in production — false is the
default. The top-up button label follows the active provider.
HitPay's config block stays. Rollback is one config revert plus its
env vars, or `PAYMENTS_PROVIDER=hitpay` per environment without a
revert commit.

**Operator note**: Polar disables a webhook endpoint after 10
consecutive failed deliveries (retries up to 10×, 10s timeout) — a
silent staging is a disabled endpoint; check the dashboard's delivery
page.

## Migration rules (load-bearing)

Simultaneous deploy lands code+schema everywhere at once; rolling
windows and rollbacks still require additive-only discipline:

1. A release ships **only additive** migrations; destructive changes
   ride a later "contract" release.
2. Review every generated migration — `DROP`, `ALTER`, new `NOT NULL`
   demand scrutiny (Ash codegen renders renames/removals as drops).
3. Backfills are batched release tasks or background jobs, never
   inline migrations.
4. New enum states and new Oban arg shapes wait a full deploy cycle
   before anything writes them.
5. `CREATE INDEX CONCURRENTLY` for indexes on real tables
   (`@disable_migration_lock`).

One-way doors (prevention only — what gate-on-demand is for):
overwriting backfills, data-losing column type changes, dropped
columns with data, **Postgres enum value removal** (unsupported —
requires type recreation), destructive rewrites.

### Gate-on-demand

Default is simultaneous deploy. For a scary migration (table rewrite,
risky constraint): pin prod in the fleet repo (one line), let staging
run it, prove it, release. Opt-in gate, not standing.

## Rollback protocol

**Rollback = roll forward through the same pipeline.** Never `kubectl
rollout undo` (Flux reasserts git state within minutes), never
`ecto.rollback` outside dev, never delete an applied migration file.

| Failure | Response |
|---|---|
| Broken deploy, no migration | Revert the app PR → new image → Flux rolls both envs. Done. |
| Additive migration, feature broke | **Revert code only; leave schema — but only if the schema remains write-compatible with the previous image** (nullable additions yes; new `NOT NULL`/constraints the old code can't satisfy → harmful-migration row). Orphaned additive schema is harmless; clean up in a later contract release. The default — counter-migrations are rare
   ([ADR-0014](adr/00014-rollback-protocol.md) Am. 1). |
| Harmful migration itself | Revert PR = code revert **+ counter-migration** (new migration N+1): revert the resource code, let the Ash migration generator diff the undo, review. One deploy, code and schema revert in lockstep. |
| One-way door | Fix forward or restore from backup. |

Manifest-caused failures (bad limits, Traefik config): revert the
**fleet repo** PR — same protocol, different repo.

## On failure: automate detection and preparation, keep the decision human

Per-merge CI gates a deploy on the **readiness gate** only (#556):
both envs serving the merge's sha with HTTP 200, bounded window. A
gate timeout (the new version never came up — an unbootable deploy)
reds the run and main, pages by email with the run URL, and a human
reverts (fleet-overlay PR or `gh pr revert`, per the rollback table
above; ADR-0015). There is **no auto-revert machinery anymore**: #556
removed the per-merge behavioral smoke (Bruno + Playwright) and the
revert leg with it, after five flake-class auto-reverts in one day —
every failed sha green on a later run, deploy-roll races all. The
structural limit that motivated the revert-branch CI dispatch
(CI-opened PRs fire no events) went with it.

The **scheduled smoke** (30-min cadence, `smoke.yml`, does not gate)
is the primary regression net for boots-fine-but-misbehaves: failures
get the annotation only, and page via the heartbeat dead-man above.
Version currency catches an env stuck on an old sha within its grace
window — the complement of the gate's never-current timeout.

### Reconcile: a deploy that never shipped

Version currency red with `deploy pipeline stuck or skipped` means main
carries a platform change no env serves. Re-dispatch the chain:

```sh
gh workflow run ci.yml --ref main
```

It runs the same vetted sequence for main's HEAD — `Platform CI`, then
`Build and push release image`, `Watch deploy`, the readiness job — and
HEAD carries that change. Idempotent: nothing pending means every lane
skips and the run is green in under a minute. Red with `no env reports a
serving sha` means both `/health` must answer first. A dispatch joins
the `ci-refs/heads/main` concurrency group, so it cancels a main run
still in flight — correct when that run is the stuck one.

A re-run executes the run's own revision of this workflow, so the
guard (#913) protects only runs whose revision carries it: those
refuse to push a superseded commit and red with this dispatch as the
remedy. A run from an older revision still pushes `latest`
unguarded — the dispatch stays the remedy there too, and remains the
way to actually ship.
