# FluxVale v2 — Project Documentation

The **FluxVale v2** repo: <https://github.com/fluxvale/fluxvale>
(kicked off 2026-08-27). What was decided, **why**, what was rejected,
what's still open. v1: <https://github.com/fluxvale/fluxvale_old>
(read-only; carry-over map in [v1-salvage.md](v1-salvage.md)).

## Document map

| Doc | Contents |
|---|---|
| [product.md](product.md) | What FluxVale is, positioning, pricing model |
| [architecture.md](architecture.md) | Settled stack, topology, environments, growth model, repo shape |
| [deployment.md](deployment.md) | Deploy pipeline, smoke tests, migration rules, rollback protocol |
| [runbooks/block-storage.md](runbooks/block-storage.md) | **Internal** operator runbook: storage beyond the self-service threshold — the capacity pool ledger, when to order a block, attach steps, approve/verify (#250) |
| [runbooks/google-oauth-client.md](runbooks/google-oauth-client.md) | **Internal** owner runbook: creating the Google OAuth client for Sign in with Google — consent screen, redirect URIs, BWS staging, launch-day flip (#642) |
| [runbooks/platform-db-dr.md](runbooks/platform-db-dr.md) | **Internal** operator runbook: platform database backup verification + isolated PITR restore drill — chain checks, exact restore commands, row evidence, teardown (#758) |
| [runbooks/private-access-edge.md](runbooks/private-access-edge.md) | **Internal** operator runbook: the private-access edge's gateway check — what each access route admits, read-only verification, the minute after a gateway pod is replaced, rollback |
| [runbooks/seo-post-launch.md](runbooks/seo-post-launch.md) | **Internal** owner runbook: post-launch SEO and AEO — the after-deploy `scripts/seo-audit.sh` gate, Search Console and Bing Webmaster in the first weeks, what keeps the sitemap and llms.txt current, the weekly analytics review, Core Web Vitals, the signs that trigger action (#962) |
| [observability.md](observability.md) | Monitoring stack, instrumentation plan, alert set |
| [mcp.md](mcp.md) | The MCP tool surface ([#484](https://github.com/fluxvale/fluxvale/issues/484)): the agent quickstart (mirrors the in-app `/settings/agents` page), the tool catalog, and the tool-surface changelog — any tool add/rename/removal updates it in the same PR; the post-signup handoff renders at `/agent` and `/llms.txt` (plus the dashboard's first-run modal) from one fixture — `/docs/agents` is the impersonal public guide |
| [pricing-calibration.md](pricing-calibration.md) | The ADR-0028 launch-gate check: price table, market anchor, density math |
| [pricing-recalibration-2026-10.md](pricing-recalibration-2026-10.md) | Recalibration for NetCup renewal costs (#200) — density model + options; **decided B′ ×1.2** (2026-10-22, shipped #206), B′-SG ×1.25 on standby |
| [design-system.md](design-system.md) | The amber design system (#178): tokens, components, storybook, wave-2 plan |
| [adr/](adr/) | One decision per file, with rationale and rejected alternatives — index in [adr/README.md](adr/README.md) |
| [journal/](journal/) | The issue journal — one entry per issue (what was learned), indexed in [journal/INDEX.md](journal/INDEX.md) |
| [knowledge/](knowledge/) | Subsystem knowledge notes — current invariants and sharp edges, one per subsystem ([knowledge/README.md](knowledge/README.md)) |
| [public/](public/) · [blog/](blog/) | The servable content home ([ADR-0044](adr/00044-public-docs-surface.md)): user docs served at `/docs` and the blog's posts, authored here and synced into the app's priv (`mix content.sync`) — the ONLY parts of this tree that reach the public site |
| [refund-policy.md](refund-policy.md) · [data-deletion.md](data-deletion.md) | Customer-facing policies — refund **published** at `/policies/refund` (#140, [ADR-0029](adr/00029-payments-adapter-selfmor.md); the page is the text of record, this doc the decision record); data-deletion still draft (its retention stance is stated in the privacy page) |
| [privacy policy](../apps/platform/lib/flux_vale_web/controllers/policy_html/privacy.html.heex) | **Published** at `/policies/privacy`; the page is the text of record |
| [open-questions.md](open-questions.md) | Everything deliberately **not** decided yet |
| [v1-salvage.md](v1-salvage.md) | What to carry over from v1 (and what to leave behind) |

## Working with these docs (humans and agents)

- **Read [adr/](adr/) before proposing changes** to infrastructure,
  deployment, or architecture. Accepted ADRs are settled — don't
  re-litigate in a work session; new evidence earns an **amendment**
  (append `## Amendment N` with date and rationale — conventions in
  [adr/README.md](adr/README.md)).
- Anything not decided lives in
  [open-questions.md](open-questions.md) — surface it, don't invent an
  answer.
- Docs describe the *target* architecture during scaffolding; update
  them in the same PR as the change.
- Process weight is a v1 scar: keep workflow machinery proportional
  to shipped product.
