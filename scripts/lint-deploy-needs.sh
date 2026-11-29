#!/usr/bin/env bash
# Deploy-gating drift guard (#906): the deploy chain waits for the
# whole CI matrix. deploy-image needs exactly [check-changes,
# matrix-green]; matrix-green needs every lane wait-for-ci knows
# about; both jobs' if-conditions keep the main-only and
# platform-output gates. A lane added to the matrix without joining
# matrix-green's needs removes the deploy's wait for it silently —
# this lint reds that day, not at the first deploy that ships while
# the lane runs.
#
# Usage: scripts/lint-deploy-needs.sh [workflow-file] — defaults to
# .github/workflows/ci.yml; scripts/test-lint-deploy-needs.sh passes
# fixtures.
set -euo pipefail

cd "$(dirname "$0")/.."

workflow="${1:-.github/workflows/ci.yml}"

# Jobs that never RUN on main (PR-only by their own if: — they
# conclude there as "skipped") — the gate must not need them. Extend
# only with a job that is skipped on EVERY main trigger.
pr_only="linked-issues platform-image"

# The deploy chain downstream of (and including) the gate, plus the
# umbrella — matrix lanes are what is left.
deploy_chain="matrix-green deploy-image watch-deploy readiness-gate wait-for-ci"

fail() {
  echo "::error file=${workflow}::$1"
  exit 1
}

# job_needs <job> — the flow-style needs list of a job block, one
# entry per line. A block-style needs list yields nothing, which the
# membership checks below turn into a loud red.
job_needs() {
  awk -v job="  $1:" '
    $0 == job { on = 1; next }
    /^  [a-z][a-z0-9-]*:$/ && on { on = 0 }
    on && /^ *needs: \[/ {
      line = $0
      sub(/^ *needs: \[/, "", line)
      sub(/\]$/, "", line)
      gsub(/, /, "\n", line)
      print line
    }
  ' "$workflow"
}

# job_names — every job key in the workflow, one per line (the root
# of the derivation: a lane defined but forgotten everywhere reds
# here, not at the first deploy it misses). Anchored under jobs: —
# the on: trigger keys (pull_request, push, workflow_dispatch) share
# the two-space key shape but are not jobs.
job_names() {
  awk '/^jobs:$/ { on = 1; next }
       on && /^  [a-z][a-z0-9-]*:$/ { sub(/:$/, "", $1); print $1 }' "$workflow"
}

# job_if <job> — the if: line of a job block (both target jobs carry
# single-line ifs).
job_if() {
  awk -v job="  $1:" '
    $0 == job { on = 1; next }
    /^  [a-z][a-z0-9-]*:$/ && on { on = 0 }
    on && /^ *if: / {
      line = $0
      sub(/^ *if: /, "", line)
      print line
      exit
    }
  ' "$workflow"
}

excluded() {
  case " $deploy_chain $pr_only check-changes " in
    *" $1 "*) return 0 ;;
    *) return 1 ;;
  esac
}

expected_matrix() {
  while IFS= read -r entry; do
    excluded "$entry" || printf '%s\n' "$entry"
  done <<<"$(job_names)"
}

# The pr_only list polices itself: every member's if must actually
# look PR-only. A member re-scoped to also run on main would silently
# escape the deploy gate — the exact drift this lint exists to catch.
for job in $pr_only; do
  pr_only_if="$(job_if "$job")"
  [ -n "$pr_only_if" ] ||
    fail "no if: found for $job — a pr_only member with no condition may run on main"
  grep -qF 'pull_request' <<<"$pr_only_if" ||
    fail "pr_only member '$job' does not look PR-only (its if must mention pull_request) — a main-running job in pr_only silently escapes the deploy gate"
done

wf_needs="$(job_needs wait-for-ci)"
[ -n "$wf_needs" ] ||
  fail "no needs: list found for wait-for-ci — did the workflow shape change? (scripts/lint-deploy-needs.sh)"

grep -qx "matrix-green" <<<"$wf_needs" ||
  fail "wait-for-ci must list matrix-green (every job joins the umbrella)"

matrix="$(expected_matrix)"
[ -n "$matrix" ] ||
  fail "derived an empty matrix set — did the workflow shape change? (scripts/lint-deploy-needs.sh)"

mg_needs="$(job_needs matrix-green)"
[ -n "$mg_needs" ] ||
  fail "no needs: list found for matrix-green — is the deploy's matrix gate gone?"

while IFS= read -r lane; do
  [ -n "$lane" ] || continue
  grep -qx "$lane" <<<"$mg_needs" ||
    fail "matrix-green does not need '$lane' — the deploy would not wait for it (scripts/lint-deploy-needs.sh)"
done <<<"$matrix"

grep -qx "check-changes" <<<"$mg_needs" ||
  fail "matrix-green must need check-changes (its outputs) — scripts/lint-deploy-needs.sh"

di_needs="$(job_needs deploy-image)"
[ -n "$di_needs" ] ||
  fail "no needs: list found for deploy-image — did the workflow shape change? (scripts/lint-deploy-needs.sh)"

di_count="$(grep -c . <<<"$di_needs")"
[ "$di_count" -eq 2 ] ||
  fail "deploy-image must need exactly [check-changes, matrix-green] — found $di_count entries"
grep -qx "check-changes" <<<"$di_needs" ||
  fail "deploy-image must need check-changes (its outputs gate the if)"
grep -qx "matrix-green" <<<"$di_needs" ||
  fail "deploy-image must need matrix-green — the deploy waits for the matrix through the gate, never through widened needs (chain-skip)"

mg_if="$(job_if matrix-green)"
[ -n "$mg_if" ] || fail "no if: found for matrix-green"
grep -qF "github.ref == 'refs/heads/main'" <<<"$mg_if" ||
  fail "matrix-green's if must stay main-only"
grep -qF '!cancelled()' <<<"$mg_if" ||
  fail "matrix-green's if must carry !cancelled() — without a status function the job chain-skips whenever a path-gated lane is skipped"

di_if="$(job_if deploy-image)"
[ -n "$di_if" ] || fail "no if: found for deploy-image"
grep -qF "github.ref == 'refs/heads/main'" <<<"$di_if" ||
  fail "deploy-image's if must stay main-only"
grep -qF "needs.check-changes.outputs.platform == 'true'" <<<"$di_if" ||
  fail "deploy-image's if must keep the platform-output gate"

echo "lint-deploy-needs: deploy-image waits for the whole matrix (matrix-green) — ok"
