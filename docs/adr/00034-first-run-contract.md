# ADR-0034: First-run contract — a deployed app is usable on first open

**Status**: Accepted
**Date**: 2026-10-20

**Context**: the first production Forgejo deploy (#181, Oct 20 2026)
ran flawlessly and was unusable — registration closed, no admin
provisioned, no sign-up option behind the URL. The catalog's posture
was operator convention, not a guarantee: `INSTALL_LOCK=true` rode
`default_env_vars`, and `DISABLE_REGISTRATION` was a *deploy-time
configurable* — a form suggestion a user could flip to `true` at
create, bricking an instance nothing could ever sign in to (the
product has no admin-provisioning path, no pod exec). A deployed app
must be claimable by its owner within one click of opening the URL;
that property needs to be catalog data the deployer honors, not a
comment in a YAML file.

**Decision**:

1. `AppVersion.first_run` (nullable, typed by `FirstRunContract`)
   declares, per app, how first open works — one generalized field for
   every catalog app:

   - `pattern` — the taxonomy atom. Three values exist today:
     `first_registered_user_admin` (registration open on first boot,
     first registrant becomes the admin), `first_open_sets_password`
     (Amendment 1), and `default_admin_credentials` (Amendment 2).
     Adding a pattern = add the
     atom to the type's known set plus a row here; nothing else in the
     machinery is pattern-specific.
   - `env` — the guaranteed env posture. `DeriveFromAppVersion`
     applies it **above** every deploy-time layer
     (`contract > user > operator defaults > configurable schema
     defaults`); a user value naming a contract key is **rejected
     loudly**, never silently overridden.
   - `forbidden_env` — keys that must never ship (operator defaults,
     configurables, user env, or the version's `instance_url_env` —
     the deployer applies that one *over* the merged env, so it too is
     in the disjointness sweep): the knobs that would break first
     open. All key comparison is **case-insensitive** — consumers fold
     env names onto config settings without preserving case (Forgejo's
     `environment-to-ini` lowercases ini sections), so an exact-string
     lock would miss `FORGEJO__Service__…` spellings of a locked key.
   - `guidance` — owner-facing text rendered on the instance page:
     what to do on first open, what to close after setup.

2. **Forgejo ships `pattern: first_registered_user_admin` with
   `env: {INSTALL_LOCK: "true"}` and `forbidden_env:
   [DISABLE_REGISTRATION]`** — deliberately *not* pinning
   `DISABLE_REGISTRATION=false` (see Rejected). Registration-open on
   first boot rides Forgejo's upstream default (`DISABLE_REGISTRATION`
   defaults to false), held by the forbidden lock; the owner closes
   sign-up in Forgejo's own site administration after claiming.
   `INSTALL_LOCK` moved out of `default_env_vars` into the contract —
   one key, one home; `ValidateFirstRunEnv` keeps the contract's keys
   out of both env-var maps.

3. Evidence for the not-pinning call: Gitea/Forgejo
   `__section__KEY` env vars are applied to `app.ini` at **every
   container start** (Gitea docker docs: "applied each time the docker
   container starts" via `environment-to-ini`; Forgejo's docs note env
   can add/modify but never *remove* `app.ini` values). Pinning
   `false` would re-open registration at every restart after the
   owner closes it in-app — a silent security regression on a public
   URL. Not shipping the key keeps the in-app close durable, and the
   forbidden lock keeps every deploy-time layer from reintroducing it.

**Adding the next catalog app** (the generalized path): decide how it
becomes claimable on first open. If an existing pattern fits, declare
`pattern` + its `env`/`forbidden_env`/`guidance`. If a new pattern is
needed (e.g. generated admin credentials, an install wizard), add the
atom to `FirstRunContract`'s known set first — the deployer's
mechanism (`env` over everything, conflicts rejected) is already
pattern-agnostic. A version with no contract must simply be usable
out of the box.

**Rejected**:

- **Pin `DISABLE_REGISTRATION=false` in the shipped env** (the issue's
  literal pair `INSTALL_LOCK + DISABLE_REGISTRATION=false`) — env
  re-applies per boot (§3), so the documented "close registration
  after setup" would be silently undone at the next pod start.
  Registration-open is enforced as a *locked absence* instead.
- **Provision an initial admin via env secret** (an admin credential
  injected at boot) — needs secret refs on the blueprint (the
  catalog-read policy comment: a secret-carrying version revisits the
  public-read policy), per-app admin semantics, and a credential
  hand-off surface in the UI. Revisit trigger: a second app whose
  first-run genuinely needs generated credentials, or managed SSO
  ([ADR-0016](00016-deferred-triggers.md)'s PocketID deferral).
- **Keep the deploy-time "Disable public sign-up" toggle** (status
  quo) — deploy time is pre-admin by definition; flipping it creates
  an unreachable instance with no recovery path (the exact #181
  failure mode). The toggle is gone from `configurable_env_vars`.
- **Wizard-based first run** (`INSTALL_LOCK=false`) — multi-step, not
  one click, and the wizard is an unattended trap behind a managed
  product's proxy; skipped forever.
- **Post-deploy env editing to flip posture later** — no such feature
  exists (env is a create-time snapshot); designing one just to close
  registration is heavier than the in-app toggle Forgejo already
  provides. Env editing may arrive for its own reasons; the contract
  does not depend on it.

**Accepted risk**: with registration open, the first *registrant*
wins the admin seat. Mitigation is the haikunate subdomain (hard to
guess) plus guidance that says claim promptly; this is the standard
posture of every self-hosted forge's first boot.

## Amendment 1: `first_open_sets_password` (#492, 2026-11-06)

ActualBudget's sync server does not fit `first_registered_user_admin`
and the atom's wording would lie in catalog data. A fresh server ships
unclaimed (`GET /account/needs-bootstrap` answers `bootstrapped:false`)
and the web UI's first open IS the claim: set the server password
(`POST /account/bootstrap`, one-time, refuses once bootstrapped).
There is no registration afterwards and no admin seat — everyone the
owner shares the password with signs in with it. The new
`first_open_sets_password` atom documents that shape (added to
`FirstRunContract`'s known set per the generalized path above).

Upstream ships server-level env knobs (login method, trusted proxies,
provider credentials), but this packaging exposes none of them as
shipped config — and the contract's `forbidden_env` lock keeps the
one injectable path to a forced claim: free-form user env (#482) can
carry upstream keys to the container, and `ACTUAL_OPENID_DISCOVERY_URL`
or `ACTUAL_OPENID_AUTHORIZATION_ENDPOINT` triggers the boot-time OIDC
bootstrap that (with injected client id and server hostname) claims
the server before the owner's first open. Those two triggers are
locked by name; the remaining OIDC knobs cannot trigger a claim
without them, and the login-method knobs cannot break the
shared-password flow (the shipped client always requests password
login and the server falls back to the active auth row). Otherwise
the contract carries empty `env` — the same mechanism-agnostic shape
as Kavita's. Verified against the real image
(`ghcr.io/actualbudget/actual-server:26.11.0`): the bootstrapped flag
and password live entirely under `/data` and survive pod recreation.

## Amendment 2: `default_admin_credentials` (#576, 2026-11-08)

Umami's first run fits neither existing atom: its own boot migrations
(not registration, not a password-set flow) insert a fixed default
admin — username `admin`, password `umami`, both pinned by upstream's
README and by the `01_init` migration that ships the bcrypt row. The
claim is sign in with the shipped credentials, then change the
password immediately. The new `default_admin_credentials` atom
documents that shape (added to `FirstRunContract`'s known set per the
generalized path above). The contract's `forbidden_env` locks the two
upstream boot flags that would skip the seeding migration and leave a
fresh install with no admin at all (`SKIP_DB_CHECK` exits check-db
before migrations run; `SKIP_DB_MIGRATION` skips the migrate step).

This is deliberately NOT the rejected "provision an initial admin via
env secret" — no credential is generated or injected; the account is
upstream's own, shipped inside the image. The rejected option's
revisit trigger ("a second app whose first-run genuinely needs
generated credentials") remains unmet.

Known tradeoff, accepted: until the owner's first sign-in the default
account is live on the instance URL with publicly documented
credentials — anyone who learns the URL in that window can claim the
install first. Held because the account is upstream's own (nothing
platform-side to mint, leak, or rotate), the URL is unlisted, and the
contract's `guidance` plus the catalog description both tell the
owner to sign in and change the password immediately. The window also
closes retroactively nowhere — a stolen-credential install is
indistinguishable from the owner's — which is why the guidance is
"immediately", not "soon". Per-app generated credentials remain the
rejected option above; a platform-side mitigation (first-boot access
gate, forced password change) would be its own amendment.

## Amendment 3: the Forgejo sign-up key is the owner's setting (#961, 2026-12-02)

Forgejo 16.0.5 (the catalog's pinned version) has no
site-administration registration switch — found on a live instance
(#961). Rejected-3's premise ("the owner closes sign-up in Forgejo's
own site administration") is false for this version, and the
`forbidden_env` lock kept every deploy-time layer from setting the
only working lever: a Forgejo owner could not close registration at
all. The key moves from `forbidden_env` to the Forgejo entry's
`configurable_env_vars` with **no default**: nothing is sent at
create, so first boot still rides the upstream open default exactly
as before, and the owner closes registration by setting
`FORGEJO__service__DISABLE_REGISTRATION` to `"true"` — through the
deploy form on a new instance, or the in-place env update
([ADR-0052](00052-instance-env-updates.md)) on a running one.

Rejected-3's other premise ("no recovery path") is outdated too: the
#731 env seam is the recovery path — an owner who sets `"true"` at
deploy and locks themselves out flips it back through the instance's
environment setting. Closing via the key is durable, which is what
the original not-pinning call (§3) actually protects: `__section__KEY`
env re-applies to `app.ini` at every container start, `app.ini` lives
on the instance volume, and a redeploy re-projects the row.

Accepted risk, stated plainly: a deploy-time `"true"` still bricks
first open until flipped back — the spec's description and the
instance guidance both say register the admin first, the Linkwarden
recipe's stance. `ALLOW_ONLY_EXTERNAL_REGISTRATION` stays out of the
catalog on purpose: set at deploy time with no auth source configured
it is the same #181 brick, and post-deploy it is already reachable
through free-form env, so a catalog boolean would add only the
dangerous half.
