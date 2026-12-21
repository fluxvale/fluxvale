# 1065 — Adopt shared workflow v0.2.0

## Links

[#1065](https://github.com/fluxvale/fluxvale/issues/1065); pull request
[#1066](https://github.com/fluxvale/fluxvale/pull/1066).

## Problem

The repo pinned the shared workflow at v0.1.0, under which the journal,
knowledge notes and the in-repo reviewer procedure stayed optional — none
existed here. v0.2.0 makes them required (shared decision 0002), so the
pin had to move through an adoption PR that installs the missing
practices and records deviations.

## Findings

- pr-check dry run before adoption: the shared script at the v0.2.0 SHA
  over the last ten merged PRs — 7 pass, 3 fail (#1051, #1047, #1045).
  The failures are reference *shape*, not missing links: two bodies say
  `Part of #N` (this repo's slice convention), one mentions `#N` bare;
  pr-check counts `Closes/Fixes/Resolves/Refs #N` only. Advisory-only,
  so nothing in history breaks and no convention changes.
- The repo already guards the closing-keyword-on-slice class
  (ci.yml's `linked-issues` job plus the body-edit workflow) — a
  different class from pr-check; both stay.
- `CLAUDE.md` is a symlink to `AGENTS.md` — one edit covers both.

## Decisions

- Pin v0.2.0 by full SHA in AGENTS.md; the required practices stated
  there concisely, pointing at the repo locations.
- Release history stays CLI-only (`apps/cli/CHANGELOG.md`, one
  changelog per shipped artifact) — recorded as the deviation in
  AGENTS.md; no root CHANGELOG.
- pr-check lands advisory and non-required: in no aggregate job, no
  ruleset change. Making it blocking is a maintainer decision.

## Follow-ups

- If the maintainer wants pr-check merge-blocking, that is a ruleset
  change on its own, never a PR's.
