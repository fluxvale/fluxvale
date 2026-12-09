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
# deploy-image's if names the gate's result itself (#955): the gate's
# !cancelled() does not exempt downstream jobs from the chain skip.
# watch-deploy and readiness-gate carry the same escape, each naming
# the job before it (#959) — the chain skip lands on every job without
# its own status function. The needs targets are pinned to the jobs
# the ifs read — an if reading a job the needs no longer lists is a
# silent never-run.
#
# The umbrella's run-cancelled flag job (#912) is pinned here too:
# wait-for-ci must need it, and its own needs must mirror wait-for-ci's
# (minus itself) so the flag is exported only after every sibling
# concludes — after the cancel on a cancelled run, never before it.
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
pr_only="linked-issues platform-image sobelow"

# The deploy chain downstream of (and including) the gate, plus the
# umbrella — matrix lanes are what is left.
deploy_chain="matrix-green deploy-image watch-deploy readiness-gate wait-for-ci"

# The umbrella's run-cancelled flag job (#912): machinery, not a
# lane — it runs no CI, so matrix-green must not wait for it.
umbrella_flag="run-cancelled"

fail() {
  echo "::error file=${workflow}::$1"
  exit 1
}

# job_needs <job> — the needs list of a job block, one entry per
# line: the bracketed flow list and the bare single-entry form
# (needs: deploy-image) both parse. A block-style needs list yields
# nothing, which the membership checks below turn into a loud red.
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
    on && /^ *needs: [a-z][a-z0-9_-]*$/ {
      line = $0
      sub(/^ *needs: /, "", line)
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

# job_if <job> — the JOB-LEVEL if: line of a job block (every pinned
# job writes it single-line, exactly four spaces in). The indent is
# load-bearing: a step-level `if:` deeper in the block must not satisfy
# a job-level pin — moving run-cancelled's `cancelled()` into its step
# (the #842 shape) passed the old any-indent match.
job_if() {
  awk -v job="  $1:" '
    $0 == job { on = 1; next }
    /^  [a-z][a-z0-9-]*:$/ && on { on = 0 }
    on && /^    if: / {
      line = $0
      sub(/^ *if: /, "", line)
      print line
      exit
    }
  ' "$workflow"
}

excluded() {
  case " $deploy_chain $pr_only check-changes $umbrella_flag " in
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

# #912: the flag rides a job, and the umbrella must list it like every
# other job.
grep -qx "$umbrella_flag" <<<"$wf_needs" ||
  fail "wait-for-ci must list $umbrella_flag (the run-cancelled flag rides needs — #912)"

rc_needs="$(job_needs "$umbrella_flag")"
[ -n "$rc_needs" ] ||
  fail "no needs: list found for $umbrella_flag — is the flag job gone? (scripts/lint-deploy-needs.sh)"

# The mirror contract (#912): the flag job is evaluated only after every
# sibling the umbrella waits on has concluded — after the cancel on a
# cancelled run. A shorter needs list can be evaluated before the cancel
# arrives and miss it: the flag reads false, the #912 recurrence.
diff <(grep -vx "$umbrella_flag" <<<"$wf_needs" | sort) \
     <(sort <<<"$rc_needs") >/dev/null ||
  fail "$umbrella_flag must need exactly wait-for-ci's needs (minus itself) — a flag job evaluated before the cancel arrives misses it (#912)"

rc_if="$(job_if "$umbrella_flag")"
[ -n "$rc_if" ] ||
  fail "no job-level if: found for $umbrella_flag — the flag must be exported under a job-level cancelled() (a step-level one reads the job's own token, #912)"
[ "$rc_if" = "cancelled()" ] ||
  fail "$umbrella_flag's if must be exactly 'cancelled()' — the service-evaluated, run-level form; anything else breaks the #842 truth table (#912)"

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
grep -qF '!cancelled()' <<<"$di_if" ||
  fail "deploy-image's if must carry !cancelled() — the gate's own status function does not exempt this job from the chain skip (#955)"
grep -qF "needs.matrix-green.result == 'success'" <<<"$di_if" ||
  fail "deploy-image's if must name the gate's result (needs.matrix-green.result == 'success') — a failed gate must hold the deploy (#955)"
di_if_exact="\${{ !cancelled() && needs.matrix-green.result == 'success' && github.ref == 'refs/heads/main' && needs.check-changes.outputs.platform == 'true' }}"
[ "$di_if" = "$di_if_exact" ] ||
  fail "deploy-image's if must be the exact pinned conjunction — a token-present but softened form can deploy through a red gate; change the if only deliberately, with this pin in the same diff (#955)"

wd_if="$(job_if watch-deploy)"
[ -n "$wd_if" ] ||
  fail "no if: found for watch-deploy — a deploy-chain job without its own escape is chain-skipped on a path-skipped run (#959)"
grep -qF '!cancelled()' <<<"$wd_if" ||
  fail "watch-deploy's if must carry !cancelled() — the chain skip lands on jobs without their own status function (#959)"
grep -qF "needs.deploy-image.result == 'success'" <<<"$wd_if" ||
  fail "watch-deploy's if must name the deploy's result (needs.deploy-image.result == 'success') — no deploy, no watch (#959)"
wd_if_exact="\${{ !cancelled() && needs.deploy-image.result == 'success' }}"
[ "$wd_if" = "$wd_if_exact" ] ||
  fail "watch-deploy's if must be the exact pinned conjunction — a token-present but softened form can watch a deploy that never validly ran; change the if only deliberately, with this pin in the same diff (#959)"

rg_if="$(job_if readiness-gate)"
[ -n "$rg_if" ] ||
  fail "no if: found for readiness-gate — a deploy-chain job without its own escape is chain-skipped on a path-skipped run (#959)"
grep -qF '!cancelled()' <<<"$rg_if" ||
  fail "readiness-gate's if must carry !cancelled() — the chain skip lands on jobs without their own status function (#959)"
grep -qF "needs.watch-deploy.result == 'success'" <<<"$rg_if" ||
  fail "readiness-gate's if must name the watch's result (needs.watch-deploy.result == 'success') — no watch, no gate (#959)"
rg_if_exact="\${{ !cancelled() && needs.watch-deploy.result == 'success' }}"
[ "$rg_if" = "$rg_if_exact" ] ||
  fail "readiness-gate's if must be the exact pinned conjunction — a token-present but softened form can gate an unwatched deploy; change the if only deliberately, with this pin in the same diff (#959)"

wd_needs="$(job_needs watch-deploy)"
[ -n "$wd_needs" ] ||
  fail "no needs: list found for watch-deploy — is the job gone? (scripts/lint-deploy-needs.sh)"
wd_count="$(grep -c . <<<"$wd_needs")"
[ "$wd_count" -eq 1 ] ||
  fail "watch-deploy must need exactly [deploy-image] — found $wd_count entries"
grep -qx "deploy-image" <<<"$wd_needs" ||
  fail "watch-deploy must need deploy-image — its if reads that job's result; a re-pointed or dropped needs makes the watch silently never run (#959)"

rg_needs="$(job_needs readiness-gate)"
[ -n "$rg_needs" ] ||
  fail "no needs: list found for readiness-gate — is the job gone? (scripts/lint-deploy-needs.sh)"
rg_count="$(grep -c . <<<"$rg_needs")"
[ "$rg_count" -eq 1 ] ||
  fail "readiness-gate must need exactly [watch-deploy] — found $rg_count entries"
grep -qx "watch-deploy" <<<"$rg_needs" ||
  fail "readiness-gate must need watch-deploy — its if reads that job's result; a re-pointed or dropped needs makes the gate silently never run (#959)"

echo "lint-deploy-needs: deploy waits for the whole matrix; the umbrella's run-cancelled flag is pinned — ok"
