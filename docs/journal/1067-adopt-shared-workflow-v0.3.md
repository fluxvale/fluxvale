# 1067 — Adopt shared workflow v0.3.0

## Links

[#1067](https://github.com/fluxvale/fluxvale/issues/1067); pull request
[#1068](https://github.com/fluxvale/fluxvale/pull/1068).

## Problem

The repo pinned workflow v0.2.0 and carried its own advisory pr-check
workflow copy, adopted in #1065. The shared repo then published v0.3.0
(`f3a87eac78e80aa01432ca887bdff4e389f891f0`), and the maintainer
activated the organization ruleset "pr-check (shared standard)" that
requires the shared pr-check workflow at that SHA on this repo's
default branch — merge-blocking. The local copy and its advisory
wording had become drift, not enforcement.

## Findings

- The ruleset (read via the org API; no settings touched) targets this
  repo's default branch and pins workflow path
  `.github/workflows/pr-check.yml` in fluxvale/.github at
  `f3a87ea…`, so deleting the local copy loses nothing: ruleset
  dispatch runs the shared file with check context `pr-check`.
- Ruleset dispatch ignores `pull_request` filters and uses the default
  activity types — a title or body edit no longer re-runs pr-check
  until the next push. The local copy's `edited` trigger is gone with
  it; body edits stay covered by the repo's linked-issues-edited
  workflow, unchanged.
- The v0.3 checker accepts `Part of #N`, so the old advisory
  exception's rationale (slice PRs failing the reference check) is
  obsolete: slice PRs pass.
- `ci.yml`'s "Wait for CI" never included the local pr-check (its own
  comment forbade adding it to any `needs` list); deleting the file
  breaks no job. The repo's required checks — CodeRabbit and Wait for
  CI — are untouched.
- The shared `pr_check.py` at the pinned SHA, dry-run against this
  PR's event JSON (title + body): passes.

## Decisions

- Delete `.github/workflows/pr-check.yml`; the organization ruleset
  owns the check. Keep the repo-specific `Linked issues` job and
  `scripts/lint-linked-issues.sh` — a stricter, different class
  (closing keyword on an incomplete slice), per decision 0003's
  repo-specific carve-out.
- AGENTS.md pins v0.3.0 at the full SHA, states pr-check is required
  and merge-blocking via the organization ruleset, removes the three
  advisory exceptions, and lists `Part of #N` among accepted
  references. The pr-review skill's checklist links move to the same
  SHA.
- The #1065 journal entry and its INDEX row keep their historical
  "advisory" wording: journal entries record what was decided at the
  time, not living guidance — AGENTS.md is the guide.

## Follow-ups

- Verify the ruleset-dispatched pr-check on this PR's head passed with
  `workflow_sha` `f3a87ea…` (recorded in the PR evidence).
- The other active repositories adopt v0.3.0 through their own PRs;
  the pin and the ruleset stay maintainer-owned.
