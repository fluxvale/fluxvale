#!/usr/bin/env bash
# Sobelow gate (#1041): the ONE command both homes run — the nightly
# pentest job (.github/workflows/pentest.yml) and the pull-request
# lane (.github/workflows/ci.yml) — so the two cannot drift. Local
# parity: `mise x -- ./scripts/sobelow-gate.sh` from the repo root is
# the same gate CI runs.
#
# Gate shape (unchanged from the pre-#1041 nightly): any finding
# outside apps/platform/.sobelow-skips reds the run (--exit low),
# --skip loads the fingerprint list, --strict makes an unparseable
# file a failure instead of a silent skip, JSON rides along for the
# artifact upload, red or green. Reproducible install: hex release
# 0.18.1, an immutable checksummed tarball, chosen over the movable
# GitHub tag; the escript compiles on the runner's BEAM.
#
# With --format json sobelow prints NOTHING to stdout, green or red;
# the verdict lives in the report. A red run therefore names its
# findings HERE (one ::error:: line each; GitHub renders them as
# check annotations) — or nowhere in the log.
set -euo pipefail

if [ ! -f apps/platform/mix.exs ]
then
  echo "run from the repo root" >&2
  exit 2
fi

mix escript.install hex sobelow 0.18.1 --force
export PATH="$HOME/.mix/escripts:$PATH"

cd apps/platform
status=0
sobelow --private --skip --exit low --strict --format json --out sobelow-report.json || status=$?

if [ "$status" -ne 0 ]
then
  echo "sobelow exited ${status} — untriaged findings (full report: apps/platform/sobelow-report.json):" >&2
  if command -v jq >/dev/null 2>&1 && [ -f sobelow-report.json ]
  then
    jq -r '.findings | to_entries[] | .value[] | "::error::\(.type) at \(.file):\(.line) (variable \(.variable // "-")) — untriaged: fix at source or add a justified .sobelow-skips entry"' sobelow-report.json >&2
  elif [ -f sobelow-report.json ]
  then
    cat sobelow-report.json >&2
  else
    echo "::error::sobelow exited ${status} without writing a report — the scan itself broke; this is not a finding verdict" >&2
  fi
  exit "$status"
fi

echo "sobelow gate: green — 0 untriaged findings (report: apps/platform/sobelow-report.json)"
