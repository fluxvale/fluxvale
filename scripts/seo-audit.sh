#!/usr/bin/env bash
# Production SEO/AEO audit (#962): the repeatable check that the DEPLOYED
# site's public SEO surface matches what the repo promises. Run it AFTER
# a deploy — it audits the live origin, never local or staging state:
#
#   scripts/seo-audit.sh [origin]      # default: https://fluxvale.com
#
# grep/curl only — no jq, no Node. Exit 1 on any FAIL, 0 on all-PASS;
# a broken fetch reads as a FAIL, never as a pass.
#
# Checks:
#   1. /sitemap.xml equals the discovered indexable set, both directions
#      (missing-from-sitemap, stale-in-sitemap), minus /about: it
#      canonicalizes to / by design, so its canonical is asserted on the
#      page instead, not in the sitemap.
#   2. Every indexable URL: HTTP 200, non-empty <title>, meta
#      description, canonical == origin+path (except /about -> /), the
#      five OG tags, and NO robots meta and NO X-Robots-Tag (the origin
#      IS the canonical host).
#   3. Every noindex URL (sign-in, invites, composer, OAuth):
#      X-Robots-Tag required on EVERY status — the plug sets the header
#      on the conn before a controller redirects or errors, so even a
#      302/400 response carries it; the robots meta required ONLY when
#      the status is 200 — a rendered page carries a head, a bare
#      redirect/400 body has no head tags, so demanding the meta there
#      would demand the impossible.
#   4. JSON-LD @type inventory per page class vs the expected map —
#      a required @type missing is a FAIL; pages where none is required
#      are never failed for it.
#   5. /llms.txt: 200, text/plain, links into <origin>/docs/ (the
#      answer-engine map lands in slice C — until it deploys this check
#      fails; the script audits the tier's exit, by design).
#   6. robots.txt: ONLY the app's own block — User-agent: * + Allow: /
#      + Sitemap: <origin>/sitemap.xml. Deliberately NOT asserted:
#      Cloudflare's managed crawler list or Content-Signal lines — the
#      operator's AI-crawler policy changes independently of this repo,
#      and this audit must stay green either way.
#
# The indexable set is discovered from the site itself: the hardcoded
# static routes (sourced from the router) plus app/post/feedback/docs
# links scraped from /catalog, /blog, /feedback, and /docs.
set -euo pipefail

# sort/comm collation must not depend on the invoking environment: the
# set arithmetic compares sorted files, so one locale.
export LC_ALL=C

if [ ! -f apps/platform/mix.exs ]
then
  echo "run from the repo root" >&2
  exit 2
fi

ORIGIN="${1:-https://fluxvale.com}"

declare -A PASS_COUNTS
declare -A FAIL_COUNTS
declare -a REASONS

# Static routes, sourced from the router
# (apps/platform/lib/flux_vale_web/router.ex): the landing, about, the
# catalog index, pricing, the roadmap, the board index, the blog index,
# the docs index, the literal /docs/agents guide, the four policies, and
# the Pocket ID guide.
STATIC_ROUTES=(
  /
  /about
  /catalog
  /pricing
  /roadmap
  /feedback
  /blog
  /docs
  /docs/agents
  /policies/refund
  /policies/terms
  /policies/acceptable-use
  /policies/privacy
  /guides/sign-in-with-pocket-id
)

# Private surfaces — robots meta AND X-Robots-Tag required, never in
# the sitemap.
NOINDEX_ROUTES=(
  /sign-in
  /sign-in/code
  /invites/accept
  /feedback/new
  /oauth/authorize
  /oauth/device
)

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() {
  local class="$1" reason="$2"
  FAIL_COUNTS[$class]=$(( ${FAIL_COUNTS[$class]:-0} + 1 ))
  REASONS+=("[$class] $reason")
}

pass() {
  local class="$1"
  PASS_COUNTS[$class]=$(( ${PASS_COUNTS[$class]:-0} + 1 ))
}

# One fetch per URL: status code on stdout, headers in $2, body in $3.
# A broken fetch prints loud stderr and surfaces as HTTP 000 — callers
# treat anything but 200 as a FAIL.
fetch() {
  local url="$1" hdr="$2" body="$3"
  rm -f "$hdr" "$body" "$work/curl.err"

  code="000"
  code="$(curl -sS --max-time 30 -D "$hdr" -o "$body" -w '%{http_code}' "$url" 2>"$work/curl.err" || true)"

  if [ -s "$work/curl.err" ]; then
    sed 's/^/  curl: /' "$work/curl.err" >&2
  fi

  printf '%s' "$code"
}

# Scrape one fetched page for its links with the given path prefix,
# deduped. Never fails: no matches is an empty set.
scrape_links() {
  local body="$1" prefix="$2"

  grep -o "href=\"$prefix[^\"]*\"" "$body" \
    | sed -e 's/^href="//' -e 's/"$//' -e 's/[?#].*$//' \
    | sort -u || true
}

# One fetch + scrape of one inventory source; echoes the scraped links.
# A failed index-page fetch is itself a FAIL — its links went
# undiscovered, so the set this audit reports on is not honest.
scrape_from() {
  local page="$1" prefix="$2" exclude="${3:-^$}"
  local code
  code="$(fetch "$ORIGIN$page" "$work/scrape.hdr" "$work/scrape.html")"

  if [ "$code" != "200" ]; then
    fail "inventory" "$page | index page fetch failed (HTTP $code) — its links could not be discovered"
    return 0
  fi

  scrape_links "$work/scrape.html" "$prefix" | grep -v "$exclude" || true
}

# The expected JSON-LD @types for a path — empty output means "none
# required", which is never a failure. The map is the launch tier's
# settled inventory (#962).
expected_ld_types() {
  local path="$1"

  case "$path" in
    /)
      printf 'Organization WebSite'
      ;;
    /pricing)
      printf 'Product AggregateOffer Brand'
      ;;
    /catalog/*)
      # Exactly one segment: /catalog/:slug. The index and anything
      # deeper require none.
      case "${path#/catalog/}" in
        */*) ;;
        *) printf 'SoftwareApplication FAQPage BreadcrumbList' ;;
      esac
      ;;
    /blog/*)
      case "${path#/blog/}" in
        */*) ;;
        *) printf 'Article' ;;
      esac
      ;;
    /docs|/docs/*)
      printf 'BreadcrumbList'
      ;;
  esac
}

echo "== seo-audit: $ORIGIN =="

# --- inventory ---------------------------------------------------------

# The indexable set: static routes + the links the index pages expose,
# scraped live. /blog/feed and /feedback/new are excluded — the feed is
# not a page, the composer is a noindex surface.
: >"$work/indexable.raw"
printf '%s\n' "${STATIC_ROUTES[@]}" >>"$work/indexable.raw"
scrape_from /catalog /catalog/ >>"$work/indexable.raw"
scrape_from /blog /blog/ '^/blog/feed$' >>"$work/indexable.raw"
scrape_from /feedback /feedback/ '^/feedback/new$' >>"$work/indexable.raw"
scrape_from /docs /docs >>"$work/indexable.raw"
sort -u "$work/indexable.raw" >"$work/indexable.txt"

# The sitemap-compare set: the indexable set minus /about (it
# canonicalizes to / by design — asserted on the page, not in the
# sitemap).
grep -v '^/about$' "$work/indexable.txt" >"$work/sitemap_expected.txt" || true

# --- check 1: the sitemap ----------------------------------------------

sitemap_code="$(fetch "$ORIGIN/sitemap.xml" "$work/sitemap.hdr" "$work/sitemap.body")"

if [ "$sitemap_code" != "200" ]; then
  fail "sitemap" "/sitemap.xml | fetch failed (HTTP $sitemap_code)"
  echo "sitemap: FAIL (HTTP $sitemap_code)"
else
  grep -o '<loc>[^<]*</loc>' "$work/sitemap.body" \
    | sed -e 's#^<loc>##' -e 's#</loc>$##' -e "s#^$ORIGIN##" \
    | sort -u >"$work/sitemap_paths.txt" || true

  missing="$(comm -23 "$work/sitemap_expected.txt" "$work/sitemap_paths.txt")"
  stale="$(comm -13 "$work/sitemap_expected.txt" "$work/sitemap_paths.txt")"

  if [ -z "$missing" ] && [ -z "$stale" ]; then
    pass "sitemap"
    echo "sitemap: PASS ($(wc -l <"$work/sitemap_paths.txt") URLs)"
  else
    fail "sitemap" "/sitemap.xml | set mismatch"
    echo "sitemap: FAIL"
    while IFS= read -r path; do
      if [ -n "$path" ]; then
        fail "sitemap" "$path | missing from sitemap"
      fi
    done <<<"$missing"
    while IFS= read -r path; do
      if [ -n "$path" ]; then
        fail "sitemap" "$path | stale in sitemap"
      fi
    done <<<"$stale"
    if [ -n "$missing" ]; then
      sed 's/^/  missing-from-sitemap: /' <<<"$missing"
    fi
    if [ -n "$stale" ]; then
      sed 's/^/  stale-in-sitemap: /' <<<"$stale"
    fi
  fi
fi

# --- checks 2-4: per-URL, the indexable set -----------------------------

echo
echo "path | status | title | canonical | og | robots | ld-types"

while IFS= read -r path; do
  [ -n "$path" ] || continue
  hdr="$work/page.hdr"
  body="$work/page.html"
  code="$(fetch "$ORIGIN$path" "$hdr" "$body")"

  if [ "$code" != "200" ]; then
    fail "page" "$path | HTTP $code (expected 200)"
    printf '%s | %s | - | - | - | - | -\n' "$path" "$code"
    continue
  fi

  # Title: present and non-empty, flattened to one line for the row.
  # <title> can carry attributes in the deployed head (phx-r) — match
  # the tag, not a specific attribute order.
  title="$(grep -m1 -o '<title[^>]*>[^<]*</title>' "$body" || true)"
  title="${title#*>}"
  title="${title%</title>}"
  title="${title//|//}"
  title="$(printf '%s' "$title" | tr '\n\t' '  ' | sed 's/  */ /g; s/^ //; s/ $//')"
  title="$(printf '%.48s' "$title")"
  if [ -z "$title" ]; then
    title="missing"
    fail "page" "$path | <title> missing or empty"
  fi

  # Canonical: present and equal to origin+path (/about canonicalizes
  # to / by design). The <link> tag can carry attributes before
  # rel="canonical" (phx-r) — scan ALL link tags, then pick the
  # canonical one, so another link rendering first cannot break the
  # match; the second grep takes the canonical tag itself.
  canonical="$(grep -o '<link[^>]*>' "$body" | grep -m1 'rel="canonical"' || true)"
  canonical="${canonical#*href=\"}"
  canonical="${canonical%%\"*}"

  if [ "$path" = "/about" ]; then
    expected_canonical="$ORIGIN/"
  else
    expected_canonical="$ORIGIN$path"
  fi

  canonical_ok="yes"
  if [ "$canonical" != "$expected_canonical" ]; then
    canonical_ok="no"
    fail "page" "$path | canonical ${canonical:-missing} != expected $expected_canonical"
  fi

  # Meta description: present (attribute order agnostic — the deployed
  # head carries phx-r on the tags).
  if ! grep -q 'name="description"' "$body"; then
    fail "page" "$path | meta description missing"
    description="missing"
  else
    description="ok"
  fi

  # The five OG tags.
  og_missing=""
  for prop in og:title og:description og:type og:url og:image; do
    if ! grep -q "property=\"$prop\"" "$body"; then
      og_missing="$og_missing $prop"
    fi
  done
  if [ -n "$og_missing" ]; then
    fail "page" "$path | og missing:${og_missing}"
    og="missing:${og_missing# }"
  else
    og="ok"
  fi

  # No robots meta, no X-Robots-Tag — the origin is the canonical host.
  # The meta tag can carry attributes before name="robots" (phx-r).
  robots="clean"
  if grep -q 'name="robots"' "$body"; then
    robots="robots-meta"
  fi
  if grep -qi '^x-robots-tag:' "$hdr"; then
    robots="${robots}+x-robots-tag"
  fi
  if [ "$robots" != "clean" ]; then
    fail "page" "$path | must not carry robots signal ($robots) on the canonical origin"
  fi

  # JSON-LD @type inventory from the ld+json script blocks.
  ld_found="$(sed -n '/ld+json/,/<\/script>/p' "$body" \
    | grep -oE '"@type": *"[^"]*"' \
    | sed -E 's/^"@type": *"//; s/"$//' \
    | sort -u | tr '\n' ' ' || true)"
  ld_found="${ld_found% }"
  ld_display="${ld_found:-none}"

  expected_ld="$(expected_ld_types "$path")"
  if [ -n "$expected_ld" ]; then
    ld_missing=""
    for wanted in $expected_ld; do
      case " $ld_found " in
        *" $wanted "*) ;;
        *) ld_missing="$ld_missing $wanted" ;;
      esac
    done
    if [ -n "$ld_missing" ]; then
      fail "jsonld" "$path | JSON-LD missing:${ld_missing}"
    else
      pass "jsonld"
    fi
  fi

  if [ "$title" != "missing" ] && [ "$description" = "ok" ] && [ -z "$og_missing" ] \
    && [ "$robots" = "clean" ] && [ "$canonical_ok" = "yes" ]; then
    pass "page"
  fi

  printf '%s | %s | %s | %s | %s | %s | %s\n' \
    "$path" "$code" "$title" "${canonical:-missing}" "$og" "$robots" "$ld_display"
done <"$work/indexable.txt"

# --- check 3: the noindex set -------------------------------------------

echo

for path in "${NOINDEX_ROUTES[@]}"; do
  hdr="$work/noindex.hdr"
  body="$work/noindex.html"
  code="$(fetch "$ORIGIN$path" "$hdr" "$body")"

  has_meta="no"
  has_header="no"
  if [ -s "$body" ] && grep -q 'name="robots"' "$body"; then
    has_meta="yes"
  fi
  if [ -s "$hdr" ] && grep -qi '^x-robots-tag:' "$hdr"; then
    has_header="yes"
  fi

  # Status-aware by design: the header rides EVERY response (the plug
  # sets it on the conn before a controller redirects or errors), but
  # the robots meta can only exist in a rendered head — required on a
  # 200, impossible on a bare 302/400 body and never demanded there.
  noindex_ok="yes"
  if [ "$has_header" = "no" ]; then
    noindex_ok="no"
    fail "noindex" "$path | X-Robots-Tag header missing (HTTP $code)"
  fi
  if [ "$code" = "200" ] && [ "$has_meta" = "no" ]; then
    noindex_ok="no"
    fail "noindex" "$path | robots meta missing (HTTP $code)"
  fi
  if [ "$noindex_ok" = "yes" ]; then
    pass "noindex"
  fi

  if [ "$has_meta" = "yes" ] && [ "$has_header" = "yes" ]; then
    robots="meta+header"
  elif [ "$has_meta" = "yes" ]; then
    robots="meta-only"
  elif [ "$has_header" = "yes" ]; then
    robots="header-only"
  else
    robots="none"
  fi

  printf '%s | %s | - | - | - | %s | -\n' "$path" "$code" "$robots"
done

# --- check 5: /llms.txt --------------------------------------------------

echo
llms_code="$(fetch "$ORIGIN/llms.txt" "$work/llms.hdr" "$work/llms.body")"

if [ "$llms_code" != "200" ]; then
  fail "llms-txt" "/llms.txt | fetch failed (HTTP $llms_code)"
  echo "llms.txt: FAIL (HTTP $llms_code)"
else
  content_type="$(grep -i '^content-type:' "$work/llms.hdr" | tr -d '\r' || true)"
  docs_link="no"
  if grep -qF "$ORIGIN/docs/" "$work/llms.body"; then
    docs_link="yes"
  fi

  if printf '%s' "$content_type" | grep -q 'text/plain' && [ "$docs_link" = "yes" ]; then
    pass "llms-txt"
    echo "llms.txt: PASS ($content_type)"
  else
    fail "llms-txt" "/llms.txt | content-type '${content_type:-none}', docs links: $docs_link (expected text/plain + $ORIGIN/docs/ links)"
    echo "llms.txt: FAIL"
  fi
fi

# --- check 6: robots.txt — the app's own block only ----------------------

robots_code="$(fetch "$ORIGIN/robots.txt" "$work/robots.hdr" "$work/robots.body")"

if [ "$robots_code" != "200" ]; then
  fail "robots-txt" "/robots.txt | fetch failed (HTTP $robots_code)"
  echo "robots.txt: FAIL (HTTP $robots_code)"
else
  # ONLY the app's own block. Cloudflare's managed crawler list and
  # Content-Signal lines are the operator's policy, outside this repo —
  # never asserted here (see the header).
  robots_gap=""
  grep -q '^User-agent: \*$' "$work/robots.body" || robots_gap="$robots_gap 'User-agent: *'"
  grep -q '^Allow: /$' "$work/robots.body" || robots_gap="$robots_gap 'Allow: /'"
  grep -q "^Sitemap: $ORIGIN/sitemap.xml$" "$work/robots.body" || robots_gap="$robots_gap 'Sitemap: $ORIGIN/sitemap.xml'"

  if [ -z "$robots_gap" ]; then
    pass "robots-txt"
    echo "robots.txt: PASS"
  else
    fail "robots-txt" "/robots.txt | missing:${robots_gap}"
    echo "robots.txt: FAIL"
  fi
fi

# --- summary --------------------------------------------------------------

echo
echo "== summary ($ORIGIN) =="
total_fail=0
for class in sitemap page noindex jsonld llms-txt robots-txt inventory; do
  p="${PASS_COUNTS[$class]:-0}"
  f="${FAIL_COUNTS[$class]:-0}"
  total_fail=$(( total_fail + f ))
  printf '%-12s %s PASS / %s FAIL\n' "$class" "$p" "$f"
done

echo
if [ "$total_fail" -gt 0 ]; then
  echo "== FAIL ($total_fail) =="
  for reason in "${REASONS[@]}"; do
    echo "  $reason"
  done
  exit 1
fi

echo "all PASS"
exit 0
