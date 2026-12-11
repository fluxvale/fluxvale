#!/usr/bin/env bash
# Tests for scripts/lint-deploy-needs.sh — fixture workflows, one per
# failure class, plus the passing shape. Runs in the check-changes CI
# job next to test-deploy-watermark.sh; nothing here needs a network.
set -euo pipefail

cd "$(dirname "$0")/.."

lint=./scripts/lint-deploy-needs.sh
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/ok.yml" <<'EOF'
jobs:
  check-changes:
    runs-on: ubuntu-24.04
  platform:
    needs: [check-changes]
  cli-gates:
    needs: [check-changes]
  linked-issues:
    if: github.event_name == 'pull_request'
  platform-image:
    needs: [check-changes, platform]
    if: github.event_name == 'pull_request' && needs.check-changes.outputs.platform == 'true'
  sobelow:
    needs: [check-changes]
    if: github.event_name == 'pull_request' && needs.check-changes.outputs.platform == 'true'
  matrix-green:
    needs: [check-changes, platform, cli-gates]
    if: ${{ !cancelled() && github.ref == 'refs/heads/main' }}
    steps:
      - run: echo ok
  deploy-image:
    needs: [check-changes, matrix-green]
    if: ${{ !cancelled() && needs.matrix-green.result == 'success' && github.ref == 'refs/heads/main' && needs.check-changes.outputs.platform == 'true' }}
  watch-deploy:
    needs: [deploy-image]
    if: ${{ !cancelled() && needs.deploy-image.result == 'success' }}
  readiness-gate:
    needs: [watch-deploy]
    if: ${{ !cancelled() && needs.watch-deploy.result == 'success' }}
  run-cancelled:
    needs: [check-changes, platform, cli-gates, linked-issues, platform-image, sobelow, matrix-green, deploy-image, watch-deploy, readiness-gate]
    if: cancelled()
    steps:
      - run: echo flag
  wait-for-ci:
    needs: [check-changes, platform, cli-gates, linked-issues, platform-image, sobelow, matrix-green, deploy-image, watch-deploy, readiness-gate, run-cancelled]
    if: always()
EOF

sed 's/needs: \[check-changes, platform, cli-gates\]/needs: [check-changes, platform]/' "$tmp/ok.yml" >"$tmp/missing-lane.yml"
sed 's/needs: \[check-changes, matrix-green\]/needs: [check-changes, platform]/' "$tmp/ok.yml" >"$tmp/deploy-rewidened.yml"
sed "s/if: \${{ !cancelled() && github.ref == 'refs\/heads\/main' }}/if: \${{ github.ref == 'refs\/heads\/main' }}/" "$tmp/ok.yml" >"$tmp/weakened-if.yml"
sed '/run-cancelled]$/s/matrix-green, //' "$tmp/ok.yml" >"$tmp/umbrella-miss.yml"
sed "/^  linked-issues:\$/,/^  platform-image:\$/ s/if: github.event_name == 'pull_request'/if: github.event_name == 'push'/" "$tmp/ok.yml" >"$tmp/pr-only-unscoped.yml"
sed 's/watch-deploy, readiness-gate, run-cancelled]/watch-deploy, readiness-gate]/' "$tmp/ok.yml" >"$tmp/umbrella-forgot-flag.yml"
sed "/^  run-cancelled:\$/,/^  wait-for-ci:\$/ { /^    if: cancelled()\$/d; s/^      - run: echo flag\$/&\n        if: cancelled()/; }" "$tmp/ok.yml" >"$tmp/flag-if-in-step.yml"
sed "/^  run-cancelled:\$/,/^    if: cancelled()\$/ s/ platform,//" "$tmp/ok.yml" >"$tmp/flag-needs-diverged.yml"
sed "s/if: cancelled()/if: always()/" "$tmp/ok.yml" >"$tmp/flag-if-weakened.yml"
sed "s/if: \${{ !cancelled() && needs.matrix-green.result == 'success' && github.ref == 'refs\/heads\/main' && needs.check-changes.outputs.platform == 'true' }}/if: github.ref == 'refs\/heads\/main' \&\& needs.check-changes.outputs.platform == 'true'/" "$tmp/ok.yml" >"$tmp/deploy-if-plain.yml"
sed "s/needs.matrix-green.result == 'success' && //" "$tmp/ok.yml" >"$tmp/deploy-if-loses-result.yml"
sed "/^  deploy-image:\$/,/^  watch-deploy:\$/ s/!cancelled()/always()/" "$tmp/ok.yml" >"$tmp/deploy-if-always.yml"
sed "/^  deploy-image:\$/,/^  watch-deploy:\$/ s/ && / || /" "$tmp/ok.yml" >"$tmp/deploy-if-or.yml"
sed "/^    if: \${{ !cancelled() && needs.deploy-image.result == 'success' }}\$/d" "$tmp/ok.yml" >"$tmp/watch-no-if.yml"
sed "/^  watch-deploy:\$/,/^  readiness-gate:\$/ s/ && / || /" "$tmp/ok.yml" >"$tmp/watch-if-or.yml"
sed "s/ && needs.deploy-image.result == 'success'//" "$tmp/ok.yml" >"$tmp/watch-loses-result.yml"
sed "/^  watch-deploy:\$/,/^  readiness-gate:\$/ s/!cancelled()/always()/" "$tmp/ok.yml" >"$tmp/watch-if-always.yml"
sed "/^    if: \${{ !cancelled() && needs.watch-deploy.result == 'success' }}\$/d" "$tmp/ok.yml" >"$tmp/readiness-no-if.yml"
sed "/^  readiness-gate:\$/,/^  run-cancelled:\$/ s/ && / || /" "$tmp/ok.yml" >"$tmp/readiness-if-or.yml"
sed "s/ && needs.watch-deploy.result == 'success'//" "$tmp/ok.yml" >"$tmp/readiness-loses-result.yml"
sed "/^  readiness-gate:\$/,/^  run-cancelled:\$/ s/!cancelled()/always()/" "$tmp/ok.yml" >"$tmp/readiness-if-always.yml"
sed "/^  watch-deploy:\$/,/^  readiness-gate:\$/ s/needs: \[deploy-image\]/needs: [matrix-green]/" "$tmp/ok.yml" >"$tmp/watch-needs-repointed.yml"
sed "/^  watch-deploy:\$/,/^  readiness-gate:\$/ { /^    needs: \[deploy-image\]\$/d; }" "$tmp/ok.yml" >"$tmp/watch-needs-gone.yml"
sed "/^  readiness-gate:\$/,/^  run-cancelled:\$/ s/needs: \[watch-deploy\]/needs: [deploy-image]/" "$tmp/ok.yml" >"$tmp/readiness-needs-repointed.yml"
sed "/^  readiness-gate:\$/,/^  run-cancelled:\$/ { /^    needs: \[watch-deploy\]\$/d; }" "$tmp/ok.yml" >"$tmp/readiness-needs-gone.yml"
# A PR-only lane the lint's pr_only list does not know (the "workflow
# gained a lane and nobody told the lint" shape): it falls out of
# pr_only into the expected matrix, and matrix-green reds on it.
cp "$tmp/ok.yml" "$tmp/stale-lane.yml"
cat >>"$tmp/stale-lane.yml" <<'EOF'
  stale-lane:
    if: github.event_name == 'pull_request'
EOF

pass=0
failed=0

expect_pass() {
  local name="$1" fixture="$2" out rc
  if out="$("$lint" "$fixture" 2>&1)"; then rc=0; else rc=$?; fi
  if [ "$rc" -eq 0 ]; then
    echo "ok    $name"
    pass=$((pass + 1))
  else
    echo "FAIL  $name: lint exited $rc: $out"
    failed=$((failed + 1))
  fi
}

expect_fail() {
  local name="$1" fixture="$2" want="$3" out rc
  if out="$("$lint" "$fixture" 2>&1)"; then rc=0; else rc=$?; fi
  if [ "$rc" -ne 0 ] && grep -qF "$want" <<<"$out"; then
    echo "ok    $name"
    pass=$((pass + 1))
  else
    echo "FAIL  $name: wanted a red mentioning '$want', got rc=$rc: $out"
    failed=$((failed + 1))
  fi
}

expect_pass "the passing shape" "$tmp/ok.yml"
expect_fail "a lane missing from matrix-green's needs" "$tmp/missing-lane.yml" "does not need 'cli-gates'"
expect_fail "deploy-image re-widened past the gate" "$tmp/deploy-rewidened.yml" "must need matrix-green"
expect_fail "the gate's if lost its status function" "$tmp/weakened-if.yml" "!cancelled()"
expect_fail "the umbrella forgot the gate" "$tmp/umbrella-miss.yml" "must list matrix-green"
expect_fail "a pr_only member that runs on main" "$tmp/pr-only-unscoped.yml" "pr_only member 'linked-issues'"
expect_fail "a PR-only lane the lint was not told about" "$tmp/stale-lane.yml" "matrix-green does not need 'stale-lane'"
expect_fail "the umbrella forgot the flag job" "$tmp/umbrella-forgot-flag.yml" "must list run-cancelled"
expect_fail "the flag job's needs diverged from the umbrella's" "$tmp/flag-needs-diverged.yml" "must need exactly"
expect_fail "the flag job's if lost its cancelled()" "$tmp/flag-if-weakened.yml" "must be exactly 'cancelled()'"
expect_fail "the flag's if moved into its step (the #842 shape)" "$tmp/flag-if-in-step.yml" "no job-level if: found for run-cancelled"
expect_fail "the deploy's if lost its status function (the #955 shape)" "$tmp/deploy-if-plain.yml" "!cancelled()"
expect_fail "the deploy's if stopped naming the gate's result" "$tmp/deploy-if-loses-result.yml" "needs.matrix-green.result"
expect_fail "the deploy's if swapped to always()" "$tmp/deploy-if-always.yml" "!cancelled()"
expect_fail "the deploy's if softened a conjunction to ||" "$tmp/deploy-if-or.yml" "exact pinned conjunction"
expect_fail "the watch's if is gone (the #959 shape)" "$tmp/watch-no-if.yml" "no if: found for watch-deploy"
expect_fail "the watch's if softened a conjunction to ||" "$tmp/watch-if-or.yml" "exact pinned conjunction"
expect_fail "the watch's if stopped naming the deploy's result" "$tmp/watch-loses-result.yml" "needs.deploy-image.result"
expect_fail "the watch's if swapped to always()" "$tmp/watch-if-always.yml" "!cancelled()"
expect_fail "the gate's if is gone (the #959 shape)" "$tmp/readiness-no-if.yml" "no if: found for readiness-gate"
expect_fail "the gate's if softened a conjunction to ||" "$tmp/readiness-if-or.yml" "exact pinned conjunction"
expect_fail "the gate's if stopped naming the watch's result" "$tmp/readiness-loses-result.yml" "needs.watch-deploy.result"
expect_fail "the gate's if swapped to always()" "$tmp/readiness-if-always.yml" "!cancelled()"
expect_fail "the watch's needs re-pointed away from the deploy" "$tmp/watch-needs-repointed.yml" "must need deploy-image"
expect_fail "the watch's needs deleted" "$tmp/watch-needs-gone.yml" "no needs: list found for watch-deploy"
expect_fail "the gate's needs re-pointed away from the watch" "$tmp/readiness-needs-repointed.yml" "must need watch-deploy"
expect_fail "the gate's needs deleted" "$tmp/readiness-needs-gone.yml" "no needs: list found for readiness-gate"

if [ "$failed" -gt 0 ]; then
  echo "FAIL  $failed of $((pass + failed)) cases failed"
  exit 1
fi

echo "ok    all $pass cases passed"
