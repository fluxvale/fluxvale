#!/usr/bin/env bash
# Sobelow gate (#1041): the one command the gate's homes share — this
# script. The nightly pentest job (.github/workflows/pentest.yml)
# runs it today; the pull-request lane (.github/workflows/ci.yml)
# joins it in #1041's lane PR, so the command and the sobelow pin
# cannot fork between the homes (the BEAM pin, setup, and artifact
# upload stay per-job either way). Local parity: `mise x --
# ./scripts/sobelow-gate.sh` from the repo root is the same gate CI
# runs.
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
# check annotations) — or, when the report itself is unusable, a
# broken-run error instead, never a silent red.
set -euo pipefail

if [ ! -f apps/platform/mix.exs ]
then
  echo "run from the repo root" >&2
  exit 2
fi

mix escript.install hex sobelow 0.18.1 --force
# Mix is the source of truth for where the escript landed — the install
# task itself writes to Mix.path_for(:escripts) (MIX_HOME first, then
# MIX_XDG, then the ~/.mix default). Ask it, expand it absolute (a
# relative MIX_HOME must anchor to the invocation dir, not the app dir
# the cd below moves to), and prepend it so no stale escript in any
# layout can shadow the pinned 0.18.1. A failed lookup fails the run
# here, loudly — never run an unverified escript.
escripts_dir="$(mix eval --no-mix-exs 'IO.puts(Path.expand(Mix.path_for(:escripts)))')"
[ -n "$escripts_dir" ] || { echo "::error::mix eval returned no escripts dir — the toolchain lookup broke; this is not a finding verdict" >&2; exit 2; }
export PATH="$escripts_dir:$PATH"

cd apps/platform
# Fail closed on stale reports: a scan that dies before writing must not
# re-read the previous run's findings (the -s guards below depend on it).
rm -f sobelow-report.json
status=0
sobelow --private --skip --exit low --strict --format json --out sobelow-report.json || status=$?

if [ "$status" -ne 0 ]
then
  dump=""
  if [ -s sobelow-report.json ] && command -v jq >/dev/null 2>&1
  then
    dump="$(jq -r '.findings | to_entries[] | .value[] | "::error::\(.type) at \(.file):\(.line) (variable \(.variable // "-")) — untriaged: fix at source or add a justified .sobelow-skips entry"' sobelow-report.json 2>/dev/null || true)"
  fi
  if [ -n "$dump" ]
  then
    echo "sobelow exited ${status} — untriaged findings (full report: apps/platform/sobelow-report.json):" >&2
    printf '%s\n' "$dump" >&2
  elif [ -s sobelow-report.json ]
  then
    echo "::error::sobelow exited ${status}; the report yielded no parseable findings — raw report follows. A red with no findings named is a broken run, not a finding verdict" >&2
    cat sobelow-report.json >&2
  else
    echo "::error::sobelow exited ${status} without a usable report — the scan itself broke; this is not a finding verdict" >&2
  fi
  exit "$status"
fi

echo "sobelow gate: green — 0 untriaged findings (report: apps/platform/sobelow-report.json)"
