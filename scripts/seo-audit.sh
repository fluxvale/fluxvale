#!/usr/bin/env bash
# Production SEO/AEO audit (#962): the repeatable check that the DEPLOYED
# site's public SEO surface matches what the repo promises. Run it AFTER
# a deploy — it audits the live origin, never local or staging state:
#
#   scripts/seo-audit.sh [origin]      # default: https://fluxvale.com
#
# grep/sed/awk/od/tr/head/wc/comm/sort/mktemp/rm/curl only — no jq, no
# Node. Exit 1 on any FAIL, 0 on all-PASS.
#
# Checks:
#   1. /sitemap.xml equals the discovered indexable set, both directions
#      (missing-from-sitemap, stale-in-sitemap), minus /about: it
#      canonicalizes to / by design, so its canonical is asserted on the
#      page instead, not in the sitemap.
#   2. Every indexable URL: HTTP 200, non-empty <title>, meta
#      description, canonical == origin+path (except /about -> /), the
#      five OG tags, and NO robots meta and NO X-Robots-Tag (the origin
#      IS the canonical host). The og:image is checked against the
#      served file, one verdict per URL, first failure wins: exactly
#      one tag, absolute on the origin, og:image:width/height present
#      and equal to the real dimensions, the file answering 200 with an
#      image content type at a determinable byte size, PNG dimensions
#      read from the IHDR header (a 24-byte range fetch, the bytes
#      parsed with od and bash arithmetic). Cards (/images/og/* and
#      the site default) are 1200x630 and at most 300 KB, catalog
#      screenshots (/images/catalog/*) at least 1200 wide and at most
#      1 MB. The site default is a FAIL on /, /about, /pricing,
#      /catalog, /catalog/:slug, /compare, /compare/:slug, /blog,
#      /docs, /docs/* and /policies/*, allowed on blog posts and
#      /roadmap. Each unique image is fetched once. Comparison pages
#      (/compare/:slug) also run the `compare` class: the body must
#      render a `last verified` line carrying a parseable Month YYYY
#      (missing or unparseable is a FAIL), and the row's `verified`
#      field shows the parsed date and its age in days. The age alone
#      is never a FAIL — a stale date is the weekly review's action
#      item (docs/runbooks/seo-post-launch.md), not a deploy gate.
#   3. Every noindex URL (sign-in, invites, OAuth):
#      X-Robots-Tag carrying a BLOCKING directive (the comma-separated
#      token noindex or none, case-insensitive) on EVERY status — the
#      plug sets the header on the conn before a controller redirects
#      or errors, so even a 302/400 response carries it; the robots
#      meta carrying the same blocking directive ONLY when the status
#      is 200 — a rendered page has a head, a bare redirect/400 body
#      has none, so the meta is impossible there, not missing.
#      Directive VALUES are checked, not tag existence.
#   4. JSON-LD @type inventory per page class vs the expected map —
#      a required @type missing is a FAIL; pages where none is required
#      are never failed for it. FAQPage is granted only to the
#      one-segment catalog pages, the one-segment comparison pages and
#      /docs/help/faq, found on any other indexable URL is a FAIL.
#   5. /llms.txt: 200, text/plain, links into <origin>/docs/, and the
#      .md page links equal the sitemap's page-level docs URLs, both
#      directions; the /compare/<slug>.md links likewise equal the
#      sitemap's /compare/ URLs. Both files read one loader, so a
#      mismatch means one of them drifted.
#   6. robots.txt: ONLY the app's own block — `User-agent: *` with
#      `Allow: /` inside that group, plus the global
#      `Sitemap: <origin>/sitemap.xml` line. Deliberately NOT asserted:
#      Cloudflare's managed crawler list or Content-Signal lines — the
#      operator's AI-crawler policy changes independently of this repo,
#      and this audit must stay green either way.
#   7. The retired addresses (#993): /guides/sign-in-with-pocket-id
#      answers 301 with Location: /docs/guides/sign-in-with-pocket-id
#      — the old address keeps working, pointed at its docs page.
#
# The HTTP status is the live signal: a non-200 on an indexable URL
# reads as a FAIL. A
# transport exit from curl inside fetch() is NOT seen by its callers
# today, every call site reads fetch() through a command substitution,
# so a truncated 200 passes there. Known gap, the full repair is a
# follow-up to the launch pass (#962). The og:image checks carry their
# own transport arm instead: resolve_image runs in the current shell,
# reads curl's exit itself, and a dead image fetch fails the URL that
# serves it.
#
# The indexable set is discovered from the site itself: the hardcoded
# static routes (sourced from the router) plus app/post/docs/compare
# links scraped from /catalog, /blog, /docs, and /compare.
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

# The site default og:image path, FluxValeWeb.Seo.default_og_image_path
# (apps/platform/lib/flux_vale_web/components/seo.ex): what every page
# without its own image serves.
DEFAULT_OG_IMAGE="/images/og-default.png"

# The month-year pattern a comparison page's verified line must carry
# (#992): the pages render "Last verified <Month> <YYYY>." (the
# loader's "%B %Y"). LC_ALL=C keeps the names English.
MONTH_YEAR_RE='(January|February|March|April|May|June|July|August|September|October|November|December)[[:space:]]+[0-9]{4}'

declare -A PASS_COUNTS
declare -A FAIL_COUNTS
declare -a REASONS
declare -A IMG_CACHE

# Static routes, sourced from the router
# (apps/platform/lib/flux_vale_web/router.ex): the landing, about, the
# catalog index, the compare index, pricing, the roadmap, the blog
# index, the docs index, the literal /docs/agents guide, the four
# policies, and the Pocket ID guide's docs page — pinned here beside
# the router's literal routes so the audit cannot lose it if the /docs
# index link drifts.
STATIC_ROUTES=(
  /
  /about
  /catalog
  /compare
  /pricing
  /roadmap
  /blog
  /docs
  /docs/agents
  /policies/refund
  /policies/terms
  /policies/acceptable-use
  /policies/privacy
  /docs/guides/sign-in-with-pocket-id
)

# Private surfaces — robots meta AND X-Robots-Tag required, never in
# the sitemap.
NOINDEX_ROUTES=(
  /sign-in
  /sign-in/code
  /invites/accept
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

# curl's exit status, kept apart from the HTTP status: a transport
# failure (truncated body, DNS, timeout) must read as a FAIL even when
# response headers - a 200 - already arrived, because curl -w still
# prints the status of a broken transfer.
CURL_FAIL=0

# One fetch per URL: status code on stdout, headers in $2, body in $3,
# curl's exit code in CURL_FAIL. Callers must reject a transport
# failure; a successful-but-non-200 status is the caller's call.
fetch() {
  local url="$1" hdr="$2" body="$3"
  rm -f "$hdr" "$body" "$work/curl.err"

  code="000"
  CURL_FAIL=0
  code="$(curl -sS --max-time 30 -D "$hdr" -o "$body" -w '%{http_code}' "$url" 2>"$work/curl.err")" || CURL_FAIL=$?

  if [ -s "$work/curl.err" ]; then
    sed 's/^/  curl: /' "$work/curl.err" >&2
  fi

  printf '%s' "$code"
}

# Scrape one fetched page for its links with the given path prefix,
# deduped. Never fails: no matches is an empty set.
scrape_links() {
  local body="$1" prefix="$2"

  grep -o "href=\"${prefix}[^\"]*\"" "$body" \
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

  if [ "$CURL_FAIL" != "0" ] || [ "$code" != "200" ]; then
    fail "inventory" "$page | index page fetch failed (HTTP $code, curl exit $CURL_FAIL) — its links could not be discovered"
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
    /compare/*)
      # Exactly one segment: /compare/:slug. The index and anything
      # deeper require none.
      case "${path#/compare/}" in
        */*) ;;
        *) printf 'FAQPage BreadcrumbList' ;;
      esac
      ;;
    /blog/*)
      case "${path#/blog/}" in
        */*) ;;
        *) printf 'Article' ;;
      esac
      ;;
    /docs/help/faq)
      # The FAQ page itself carries FAQPage, beside the docs
      # breadcrumb every docs page has.
      printf 'BreadcrumbList FAQPage'
      ;;
    /docs|/docs/*)
      printf 'BreadcrumbList'
      ;;
  esac
}

# The indexable paths where the site default og:image is an acceptable
# serve: blog posts (one segment) and the roadmap. Every other
# indexable path must carry its own image. /compare is deliberately
# not allowed (#992): comparison pages serve the family card
# /images/og/comparisons.png, and the og class rules (1200x630, at
# most 300 KB) apply to it unchanged.
default_og_allowed() {
  local path="$1"

  case "$path" in
    /roadmap)
      return 0
      ;;
    /blog/*)
      case "${path#/blog/}" in
        */*) return 1 ;;
        *) return 0 ;;
      esac
      ;;
  esac
  return 1
}

# The og:image size class of a served image path: og (a card) or
# catalog (a screenshot). Empty output means no class constraints,
# the universal checks still apply.
og_image_class() {
  local img="$1"

  case "$img" in
    /images/og/* | "$DEFAULT_OG_IMAGE")
      printf 'og'
      ;;
    /images/catalog/*)
      printf 'catalog'
      ;;
  esac
}

# PNG dimensions from a 24-byte head: the 8-byte signature, the chunk
# type at bytes 12..15, big-endian width and height at bytes 16..23.
# The numbers are parsed from the hex bytes with bash arithmetic, so
# byte order stays explicit and no GNU-only od flag is needed. Echoes
# "W H", fails on anything that is not a PNG head.
png_ihdr_dims() {
  local sig chunk hex

  sig="$(od -An -tx1 -N8 "$1" | tr -d ' \n')"
  chunk="$(od -An -tx1 -j12 -N4 "$1" | tr -d ' \n')"
  if [ "$sig" != "89504e470d0a1a0a" ] || [ "$chunk" != "49484452" ]; then
    return 1
  fi
  hex="$(od -An -tx1 -j16 -N8 "$1" | tr -d ' \n')"
  printf '%d %d' "$(( 16#${hex:0:8} ))" "$(( 16#${hex:8:8} ))"
}

# One fetch per unique image path, cached in IMG_CACHE: a HEAD for the
# status, content type and real byte size, plus a 24-byte range fetch
# for every image (it proves the file itself is served), with a PNG's
# IHDR dimensions parsed from those bytes. The cache entry reads
# status|type|size|width|height|rangefail|headfail, with empty fields
# where the fetch or the format gave nothing and the two failure
# fields carrying curl's exit or the odd HTTP status. Runs in the
# current shell on purpose: the cache must survive the row loop, a
# command substitution would fork it away and re-fetch per row.
resolve_image() {
  local img="$1" url st ct cl w h dims range_code range_fail head_fail

  url="$ORIGIN$img"
  if [ -n "${IMG_CACHE[$img]:-}" ]; then
    return 0
  fi

  rm -f "$work/img.hdr" "$work/img.err" "$work/img24.hdr" "$work/img24.bin"

  CURL_FAIL=0
  st="000"
  head_fail=""
  st="$(curl -sS --max-time 30 -I -D "$work/img.hdr" -o /dev/null \
    -w '%{http_code}' "$url" 2>"$work/img.err")" || CURL_FAIL=$?
  if [ "$CURL_FAIL" != "0" ]; then
    # curl can print a status line and still fail the transfer when
    # the header block is truncated, keep the exit for the verdict.
    head_fail="$CURL_FAIL"
  fi

  ct="$(grep -i '^content-type:' "$work/img.hdr" | head -n1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r' || true)"
  cl="$(grep -i '^content-length:' "$work/img.hdr" | head -n1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r' || true)"
  # The byte math downstream needs a plain decimal number or nothing,
  # a leading zero would read as octal arithmetic.
  case "$cl" in
    '' | *[!0-9]*) cl="" ;;
    *) cl=$(( 10#$cl )) ;;
  esac

  # The range fetch runs for every image: a 206 or 200 proves the file
  # itself is served, and for a PNG the first 24 bytes carry the IHDR
  # dimensions. The server may ignore the range and answer 200 with
  # the whole body, the first 24 bytes are identical either way.
  w=""
  h=""
  range_fail=""
  if [ "$CURL_FAIL" = "0" ] && [ "$st" = "200" ]; then
    CURL_FAIL=0
    range_code="$(curl -sS --max-time 30 -r 0-23 -D "$work/img24.hdr" -o "$work/img24.bin" \
      -w '%{http_code}' "$url" 2>"$work/img.err")" || CURL_FAIL=$?
    if [ "$CURL_FAIL" != "0" ]; then
      range_fail="exit $CURL_FAIL"
    elif [ "$range_code" != "206" ] && [ "$range_code" != "200" ]; then
      range_fail="http $range_code"
    elif [ "$ct" = "image/png" ] && [ "$(wc -c <"$work/img24.bin")" -ge 24 ]; then
      if dims="$(png_ihdr_dims "$work/img24.bin")"; then
        read -r w h <<<"$dims"
      fi
    fi
  fi

  # The real size: the HEAD's content-length, else the range fetch's
  # Content-Range total. Either may be absent, empty means the size is
  # unknown and the og-image verdict fails the URL for it.
  if [ -z "$cl" ] && [ -z "$range_fail" ] && [ -s "$work/img24.hdr" ]; then
    cl="$(grep -i '^content-range:' "$work/img24.hdr" | head -n1 | sed 's#^.*/##' | tr -d '\r' || true)"
    case "$cl" in
      '' | *[!0-9]*) cl="" ;;
      *) cl=$(( 10#$cl )) ;;
    esac
  fi

  # Consume the exit here, in the shell that read it: a stale nonzero
  # would leak into the callers' transport checks after this row and
  # fabricate failures in every later check.
  CURL_FAIL=0

  IMG_CACHE[$img]="$st|$ct|$cl|$w|$h|$range_fail|$head_fail"
}

echo "== seo-audit: $ORIGIN =="

# --- inventory ---------------------------------------------------------

# The indexable set: static routes + the links the index pages expose,
# scraped live. /blog/feed is excluded — the feed is not a page; the
# /compare .md alternates are excluded — machine URLs, not pages.
: >"$work/indexable.raw"
{
  printf '%s\n' "${STATIC_ROUTES[@]}"
  scrape_from /catalog /catalog/
  scrape_from /compare /compare/ '\.md$'
  scrape_from /blog /blog/ '^/blog/feed$'
  scrape_from /docs /docs
} >>"$work/indexable.raw"
sort -u "$work/indexable.raw" >"$work/indexable.txt"

# The sitemap-compare set: the indexable set minus /about (it
# canonicalizes to / by design — asserted on the page, not in the
# sitemap).
grep -v '^/about$' "$work/indexable.txt" >"$work/sitemap_expected.txt" || true

# --- check 1: the sitemap ----------------------------------------------

# Empty default: a failed sitemap fetch leaves an empty set, and the
# llms.txt docs parity below fails against it honestly.
: >"$work/sitemap_paths.txt"

sitemap_code="$(fetch "$ORIGIN/sitemap.xml" "$work/sitemap.hdr" "$work/sitemap.body")"

if [ "$CURL_FAIL" != "0" ] || [ "$sitemap_code" != "200" ]; then
  fail "sitemap" "/sitemap.xml | fetch failed (HTTP $sitemap_code, curl exit $CURL_FAIL)"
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
        printf '  missing-from-sitemap: %s\n' "$path"
      fi
    done <<<"$missing"
    while IFS= read -r path; do
      if [ -n "$path" ]; then
        fail "sitemap" "$path | stale in sitemap"
        printf '  stale-in-sitemap: %s\n' "$path"
      fi
    done <<<"$stale"
  fi
fi

# --- checks 2-4: per-URL, the indexable set -----------------------------

echo
echo "path | status | title | canonical | og | og-image | robots | ld-types | verified"

while IFS= read -r path; do
  [ -n "$path" ] || continue
  hdr="$work/page.hdr"
  body="$work/page.html"
  code="$(fetch "$ORIGIN$path" "$hdr" "$body")"

  if [ "$CURL_FAIL" != "0" ] || [ "$code" != "200" ]; then
    fail "page" "$path | HTTP $code (expected 200; curl exit $CURL_FAIL)"
    printf '%s | %s | - | - | - | - | - | - | -\n' "$path" "$code"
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

  # The served og:image, one verdict per URL, first failure wins:
  # count, origin, the default rule, the declared tags, then the file
  # itself. The fetch is cached per unique path, so 43 rows sharing
  # one image cost one fetch pair.
  og_img_tags="$(grep -o '<meta[^>]*>' "$body" | grep 'property="og:image"' || true)"
  og_img_count=0
  og_img_url=""
  if [ -n "$og_img_tags" ]; then
    og_img_count="$(printf '%s\n' "$og_img_tags" | grep -c '.' || true)"
    og_img_url="$(printf '%s\n' "$og_img_tags" | sed -n 's/.*content="\([^"]*\)".*/\1/p' | head -n1)"
  fi

  og_img_verdict=""
  img_path=""
  img_st=""
  img_ct=""
  img_size=""
  img_w=""
  img_h=""
  img_range_fail=""
  img_head_fail=""
  og_img_display="-"
  if [ "$og_img_count" -ne 1 ]; then
    og_img_verdict="$path | og:image count $og_img_count, expected exactly 1"
  else
    case "$og_img_url" in
      "$ORIGIN"/*) img_path="${og_img_url#"$ORIGIN"}" ;;
      *) og_img_verdict="$path | og:image must be absolute on the origin, got ${og_img_url:-empty}" ;;
    esac
  fi

  # A query string or fragment never changes which file a static
  # origin serves, strip both before the path is compared or
  # classified.
  img_path="${img_path%%\?*}"
  img_path="${img_path%%#*}"

  if [ -z "$og_img_verdict" ] && ! default_og_allowed "$path" \
    && [ "$img_path" = "$DEFAULT_OG_IMAGE" ]; then
    og_img_verdict="$path | serves the site default"
  fi

  decl_w="$(grep -o '<meta[^>]*>' "$body" | grep 'property="og:image:width"' | sed -n 's/.*content="\([^"]*\)".*/\1/p' | head -n1 || true)"
  decl_h="$(grep -o '<meta[^>]*>' "$body" | grep 'property="og:image:height"' | sed -n 's/.*content="\([^"]*\)".*/\1/p' | head -n1 || true)"
  if [ -z "$og_img_verdict" ] && { [ -z "$decl_w" ] || [ -z "$decl_h" ]; }; then
    og_img_verdict="$path | og:image:width/height missing"
  fi

  if [ -n "$img_path" ]; then
    resolve_image "$img_path"
    IFS='|' read -r img_st img_ct img_size img_w img_h img_range_fail img_head_fail <<<"${IMG_CACHE[$img_path]}"

    og_img_display="${img_path#/}"
    if [ -n "$img_w" ] && [ -n "$img_h" ]; then
      og_img_display="$og_img_display ${img_w}x${img_h}"
    fi
    if [ -n "$img_size" ]; then
      og_img_display="$og_img_display $(( img_size / 1024 ))KB"
    fi
  fi

  if [ -z "$og_img_verdict" ]; then
    if [ "$img_st" != "200" ]; then
      og_img_verdict="$path | og:image $img_path answered HTTP $img_st, expected 200"
    elif [ -n "$img_head_fail" ]; then
      og_img_verdict="$path | og:image $img_path head fetch incomplete, curl exit $img_head_fail"
    elif [ -n "$img_range_fail" ]; then
      case "$img_range_fail" in
        exit\ *)
          og_img_verdict="$path | og:image $img_path range fetch failed, curl exit ${img_range_fail#exit }"
          ;;
        *)
          og_img_verdict="$path | og:image $img_path range fetch answered ${img_range_fail#http }, expected 206 or 200"
          ;;
      esac
    elif ! printf '%s' "$img_ct" | grep -q '^image/'; then
      og_img_verdict="$path | og:image $img_path content type ${img_ct:-none}, expected image/*"
    elif [ "$img_ct" = "image/png" ] && [ -z "$img_w" ]; then
      og_img_verdict="$path | og:image $img_path PNG dimensions unreadable (no IHDR)"
    elif [ -z "$img_size" ]; then
      og_img_verdict="$path | og:image $img_path size unknown (no content-length, no content-range)"
    fi
  fi

  # Declared vs real. The real numbers only exist for a PNG, so a
  # non-PNG image skips this check. The class rules below still fail
  # it where a shape is demanded.
  if [ -z "$og_img_verdict" ] && [ -n "$img_w" ] \
    && { [ "$decl_w" != "$img_w" ] || [ "$decl_h" != "$img_h" ]; }; then
    og_img_verdict="$path | og:image declared ${decl_w}x${decl_h}, served ${img_w}x${img_h}"
  fi

  img_class=""
  if [ -n "$img_path" ]; then
    img_class="$(og_image_class "$img_path")"
  fi
  case "$img_class" in
    og)
      if [ -z "$og_img_verdict" ] && { [ "$img_w" != "1200" ] || [ "$img_h" != "630" ]; }; then
        og_img_verdict="$path | og:image $img_path is ${img_w:-?}x${img_h:-?}, a card is 1200x630"
      fi
      if [ -z "$og_img_verdict" ] && [ "$img_size" -gt 307200 ]; then
        og_img_verdict="$path | og:image $img_path is $img_size bytes, a card is at most 300 KB"
      fi
      ;;
    catalog)
      if [ -z "$og_img_verdict" ] && { [ -z "$img_w" ] || [ "$img_w" -lt 1200 ]; }; then
        og_img_verdict="$path | og:image $img_path is ${img_w:-unknown} wide, a screenshot is at least 1200 wide"
      fi
      if [ -z "$og_img_verdict" ] && [ "$img_size" -gt 1048576 ]; then
        og_img_verdict="$path | og:image $img_path is $img_size bytes, a screenshot is at most 1 MB"
      fi
      ;;
  esac

  if [ -n "$og_img_verdict" ]; then
    fail "og-image" "$og_img_verdict"
  else
    pass "og-image"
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

  # FAQPage is granted only where the map lists it: found on any other
  # indexable URL is a FAIL, whatever else the page carries.
  case " $ld_found " in
    *" FAQPage "*)
      case " $expected_ld " in
        *" FAQPage "*) ;;
        *) fail "jsonld" "$path | FAQPage found where the expected map does not grant it" ;;
      esac
      ;;
  esac

  # The compare check (#992), one per comparison page: the body must
  # render a `last verified` line carrying a parseable Month YYYY —
  # missing or unparseable is a FAIL. GNU date rejects the bare
  # "December 2026" form (no day component), so the parsed month is
  # anchored at day 1: the page vouches for the month, and its first
  # day is the earliest date that claim supports. The age itself is
  # NEVER a FAIL — a stale date is the weekly review's action item,
  # not a deploy gate (docs/runbooks/seo-post-launch.md).
  verified_display="-"
  case "$path" in
    /compare/*)
      case "${path#/compare/}" in
        */*) ;;
        *)
          verified_line="$(grep -i -m1 'last verified' "$body" || true)"
          # Isolate the field's own text: everything before the
          # marker is cut, so a publication date riding the same HTML
          # line (a single-line serialization) cannot stand in for
          # the verified date - the match sees only what follows
          # "Last verified", and an invalid tail fails closed.
          verified_tail="$(printf '%s\n' "$verified_line" \
            | sed 's/^.*[Ll]ast[[:space:]]\{1,\}[Vv]erified//')"
          month_year="$(printf '%s\n' "$verified_tail" \
            | grep -oiE "$MONTH_YEAR_RE" \
            | head -n1 || true)"
          verified_date=""
          if [ -n "$month_year" ]; then
            verified_date="$(date -d "1 $month_year" +%F 2>/dev/null || true)"
          fi
          if [ -z "$verified_date" ]; then
            fail "compare" "$path | no parseable last verified Month YYYY line"
            verified_display="missing"
          else
            vsec="$(date -d "$verified_date" +%s)"
            age_days=$(( ( $(date +%s) - vsec ) / 86400 ))
            verified_display="verified $verified_date (${age_days}d)"
            pass "compare"
          fi
          ;;
      esac
      ;;
  esac

  if [ "$title" != "missing" ] && [ "$description" = "ok" ] && [ -z "$og_missing" ] \
    && [ "$robots" = "clean" ] && [ "$canonical_ok" = "yes" ]; then
    pass "page"
  fi

  printf '%s | %s | %s | %s | %s | %s | %s | %s | %s\n' \
    "$path" "$code" "$title" "${canonical:-missing}" "$og" "$og_img_display" "$robots" "$ld_display" "$verified_display"
done <"$work/indexable.txt"

# --- check 3: the noindex set -------------------------------------------

echo

for path in "${NOINDEX_ROUTES[@]}"; do
  hdr="$work/noindex.hdr"
  body="$work/noindex.html"
  code="$(fetch "$ORIGIN$path" "$hdr" "$body")"

  # The directive VALUE is what crawlers obey, not the tag's
  # existence: a blocking signal is the comma-separated token
  # `noindex` or `none`, case-insensitive — `X-Robots-Tag: index` or a
  # bare tag with an `index,follow` content must not pass. Multiple
  # X-Robots-Tag header lines (CDN-appended) count when ANY carries a
  # blocking token.
  header_values=""
  if [ -s "$hdr" ]; then
    header_values="$(sed -n 's/^[Xx]-[Rr]obots-[Tt]ag:[[:space:]]*//p' "$hdr" | tr -d '\r')"
  fi
  has_header="no"
  if printf '%s\n' "$header_values" \
    | tr '[:upper:]' '[:lower:]' | tr ',' '\n' \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
    | grep -qx 'noindex\|none'; then
    has_header="yes"
  fi

  has_meta="no"
  meta_tag=""
  if [ -s "$body" ]; then
    meta_tag="$(grep -o '<meta[^>]*>' "$body" | grep -i 'name="robots"' | head -n1 || true)"
  fi
  meta_content="$(printf '%s' "$meta_tag" | sed -n 's/.*content="\([^"]*\)".*/\1/p' || true)"
  if printf '%s\n' "$meta_content" \
    | tr '[:upper:]' '[:lower:]' | tr ',' '\n' \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
    | grep -qx 'noindex\|none'; then
    has_meta="yes"
  fi

  # Status-aware by design: the header must carry a blocking directive
  # on EVERY response (the plug sets it on the conn before a controller
  # redirects or errors); the robots meta must carry one only when the
  # status is 200 — a rendered page has a head, a bare 302/400 body
  # has none, so the meta is impossible there and never demanded. A
  # transport failure fails outright regardless of status.
  noindex_ok="yes"
  if [ "$CURL_FAIL" != "0" ]; then
    noindex_ok="no"
    fail "noindex" "$path | fetch transport failure (curl exit $CURL_FAIL, HTTP $code)"
  fi
  if [ "$CURL_FAIL" = "0" ] && [ "$has_header" = "no" ]; then
    noindex_ok="no"
    fail "noindex" "$path | X-Robots-Tag missing or non-blocking — needs noindex/none (HTTP $code)"
  fi
  if [ "$CURL_FAIL" = "0" ] && [ "$code" = "200" ] && [ "$has_meta" = "no" ]; then
    noindex_ok="no"
    fail "noindex" "$path | robots meta missing or non-blocking — needs noindex/none (HTTP 200)"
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

  printf '%s | %s | - | - | - | - | %s | - | -\n' "$path" "$code" "$robots"
done

# --- check 5: /llms.txt --------------------------------------------------

echo
llms_code="$(fetch "$ORIGIN/llms.txt" "$work/llms.hdr" "$work/llms.body")"

if [ "$CURL_FAIL" != "0" ] || [ "$llms_code" != "200" ]; then
  fail "llms-txt" "/llms.txt | fetch failed (HTTP $llms_code, curl exit $CURL_FAIL)"
  echo "llms.txt: FAIL (HTTP $llms_code)"
else
  content_type="$(grep -i '^content-type:' "$work/llms.hdr" | tr -d '\r' || true)"
  docs_link="no"
  if grep -qF "$ORIGIN/docs/" "$work/llms.body"; then
    docs_link="yes"
  fi

  # Docs parity: the /docs/<section>/<slug>.md links in /llms.txt,
  # with .md stripped, must equal the sitemap's page-level docs URLs,
  # both directions. Both files read one loader, so a mismatch means
  # one of them drifted. The whole link target is extracted first (up
  # to the closing paren or a space), then the two-segment page shape
  # and the .md suffix are verified on it, so a faq.md.bak or a
  # faq.md/extra target cannot pass on its .md prefix. The origin
  # meets the regexes escaped, so no dot in it can widen the match,
  # and the slash stays unescaped since it is not a metacharacter.
  origin_re="$(printf '%s\n' "$ORIGIN" | sed 's/[][\.^$*+?{}()|-]/\\&/g')"
  grep -oE "$origin_re/docs/[^) ]+" "$work/llms.body" \
    | sed "s#^$origin_re##" \
    | grep -E '^/docs/[^/]+/[^/]+$' \
    | grep -E '\.md$' \
    | sed 's#\.md$##' \
    | sort -u >"$work/llms_docs.txt" || true
  # sitemap_paths.txt already holds origin-stripped paths, no origin
  # to escape there.
  grep -E "^/docs/[^/]+/[^/]+$" "$work/sitemap_paths.txt" \
    | sort -u >"$work/sitemap_docs.txt" || true

  llms_only="$(comm -23 "$work/llms_docs.txt" "$work/sitemap_docs.txt")"
  sitemap_only="$(comm -13 "$work/llms_docs.txt" "$work/sitemap_docs.txt")"
  parity="yes"
  if [ -n "$llms_only" ] || [ -n "$sitemap_only" ]; then
    parity="no"
  fi

  # Compare parity (#992), the docs block's shape: the
  # /compare/<slug>.md links in /llms.txt, with .md stripped, must
  # equal the sitemap's /compare/ URLs, both directions. The full
  # link target is extracted first, then the one-segment page shape
  # and the .md suffix are verified on it, so /compare/pikapods.md/x
  # or a bare /compare target cannot pass on its .md prefix. The
  # index line's target carries no trailing slash, so it never
  # matches the /compare/ prefix below.
  grep -oE "$origin_re/compare/[^) ]+" "$work/llms.body" \
    | sed "s#^$origin_re##" \
    | grep -E '^/compare/[^/]+$' \
    | grep -E '\.md$' \
    | sed 's#\.md$##' \
    | sort -u >"$work/llms_compare.txt" || true
  grep -E "^/compare/[^/]+$" "$work/sitemap_paths.txt" \
    | sort -u >"$work/sitemap_compare.txt" || true

  compare_llms_only="$(comm -23 "$work/llms_compare.txt" "$work/sitemap_compare.txt")"
  compare_sitemap_only="$(comm -13 "$work/llms_compare.txt" "$work/sitemap_compare.txt")"
  compare_parity="yes"
  if [ -n "$compare_llms_only" ] || [ -n "$compare_sitemap_only" ]; then
    compare_parity="no"
  fi

  if printf '%s' "$content_type" | grep -q 'text/plain' && [ "$docs_link" = "yes" ] \
    && [ "$parity" = "yes" ] && [ "$compare_parity" = "yes" ]; then
    pass "llms-txt"
    echo "llms.txt: PASS ($content_type, $(wc -l <"$work/llms_docs.txt") docs pages in parity, $(wc -l <"$work/llms_compare.txt") compare pages in parity)"
  else
    fail "llms-txt" "/llms.txt | content-type '${content_type:-none}', docs links: $docs_link, docs parity: $parity, compare parity: $compare_parity (expected text/plain, docs links, parity with the sitemap)"
    echo "llms.txt: FAIL"
    while IFS= read -r doc; do
      if [ -n "$doc" ]; then
        fail "llms-txt" "$doc | in llms.txt, missing from the sitemap"
        printf '  in llms.txt, not in the sitemap: %s\n' "$doc"
      fi
    done <<<"$llms_only"
    while IFS= read -r doc; do
      if [ -n "$doc" ]; then
        fail "llms-txt" "$doc | in the sitemap, missing from llms.txt"
        printf '  in the sitemap, not in llms.txt: %s\n' "$doc"
      fi
    done <<<"$sitemap_only"
    while IFS= read -r doc; do
      if [ -n "$doc" ]; then
        fail "llms-txt" "$doc | compare page in llms.txt, missing from the sitemap"
        printf '  compare page in llms.txt, not in the sitemap: %s\n' "$doc"
      fi
    done <<<"$compare_llms_only"
    while IFS= read -r doc; do
      if [ -n "$doc" ]; then
        fail "llms-txt" "$doc | compare page in the sitemap, missing from llms.txt"
        printf '  compare page in the sitemap, not in llms.txt: %s\n' "$doc"
      fi
    done <<<"$compare_sitemap_only"
  fi
fi

# --- check 6: robots.txt — the app's own block only ----------------------

robots_code="$(fetch "$ORIGIN/robots.txt" "$work/robots.hdr" "$work/robots.body")"

if [ "$CURL_FAIL" != "0" ] || [ "$robots_code" != "200" ]; then
  fail "robots-txt" "/robots.txt | fetch failed (HTTP $robots_code, curl exit $CURL_FAIL)"
  echo "robots.txt: FAIL (HTTP $robots_code)"
else
  # ONLY the app's own block. Cloudflare's managed crawler list and
  # Content-Signal lines are the operator's policy, outside this repo —
  # never asserted here (see the header). Directives belong to their
  # user-agent group, so `Allow: /` must sit in the wildcard group —
  # not in some other crawler's group while the wildcard one forbids.
  # The group is the run of lines from `User-agent: *` to the next
  # `User-agent:` line.
  wildcard_group="$(awk '
    /^[Uu]ser-[Aa]gent:/ {
      in_group = ($0 ~ /^[Uu]ser-[Aa]gent:[[:space:]]*\*[[:space:]]*$/)
      next
    }
    in_group { print }
  ' "$work/robots.body")"

  robots_gap=""
  grep -q '^User-agent: \*$' "$work/robots.body" || robots_gap="$robots_gap 'User-agent: *'"
  printf '%s\n' "$wildcard_group" | grep -q '^Allow: /$' || robots_gap="$robots_gap 'Allow: /' (inside the User-agent: * group)"
  grep -q "^Sitemap: $ORIGIN/sitemap.xml$" "$work/robots.body" || robots_gap="$robots_gap 'Sitemap: $ORIGIN/sitemap.xml'"

  if [ -z "$robots_gap" ]; then
    pass "robots-txt"
    echo "robots.txt: PASS"
  else
    fail "robots-txt" "/robots.txt | missing:${robots_gap}"
    echo "robots.txt: FAIL"
  fi
fi

# --- check 7: retired addresses (#993) ------------------------------------

# The guide's old address must keep working: a permanent 301 pointing
# at its docs page, for every link and crawler still holding it. One
# verdict per address.
echo

# One address today; the loop is the shape future retired addresses
# join, so the single-element list is deliberate (shellcheck SC2043).
# shellcheck disable=SC2043
for path in /guides/sign-in-with-pocket-id; do
  hdr="$work/redirect.hdr"
  body="$work/redirect.html"
  # Called in the current shell, never through a command substitution:
  # fetch assigns CURL_FAIL beside code, and a substitution would fork
  # the transport verdict away — a truncated body behind a live 301
  # would pass (the header's known-gap note, kept out of this check).
  fetch "$ORIGIN$path" "$hdr" "$body" >/dev/null

  location=""
  if [ -s "$hdr" ]; then
    location="$(grep -i '^location:' "$hdr" | head -n1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r' || true)"
  fi

  expected_location="/docs/guides/sign-in-with-pocket-id"
  if [ "$CURL_FAIL" != "0" ]; then
    fail "redirects" "$path | fetch transport failure (curl exit $CURL_FAIL, HTTP $code)"
  elif [ "$code" = "301" ] && [ "$location" = "$expected_location" ]; then
    pass "redirects"
  else
    fail "redirects" "$path | HTTP $code, Location ${location:-missing} — expected 301 to $expected_location"
  fi

  printf '%s | %s | %s\n' "$path" "$code" "${location:--}"
done

# --- summary --------------------------------------------------------------

echo
echo "== summary ($ORIGIN) =="
total_fail=0
for class in sitemap page og-image noindex jsonld compare llms-txt robots-txt redirects inventory; do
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
