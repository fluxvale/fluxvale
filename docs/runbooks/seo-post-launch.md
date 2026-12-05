# Runbook: post-launch SEO and AEO

**Internal.** The recurring checks for fluxvale.com's search and
answer-engine surface after launch. The audit is the deploy gate,
Search Console and the analytics review are the weekly cadence. The
SEO architecture behind these checks is
[ADR-0025](../adr/00025-seo-content-architecture.md).

## 1. After every deploy

From the repo root:

```sh
bash scripts/seo-audit.sh
```

The script audits the live origin, `https://fluxvale.com` by default
(pass another origin as the first argument, for inspecting one page's
tags: the all-PASS bar holds only for the canonical production
origin, since the sitemap and every canonical are pinned to it). A
run prints a per-URL table, then the summary block. On production the
run must end `all PASS` with exit 0, and the summary block goes into
the deploy note:

```
== summary (https://fluxvale.com) ==
sitemap      1 PASS / 0 FAIL
page         44 PASS / 0 FAIL
og-image     44 PASS / 0 FAIL
noindex      5 PASS / 0 FAIL
jsonld       35 PASS / 0 FAIL
compare      1 PASS / 0 FAIL
llms-txt     1 PASS / 0 FAIL
robots-txt   1 PASS / 0 FAIL
redirects    1 PASS / 0 FAIL
inventory    0 PASS / 0 FAIL

all PASS
```

Counts grow as content ships. What must hold: every row `0 FAIL` and
the last line `all PASS`. The per-URL table carries a `verified`
column: comparison pages show `verified <YYYY-MM-DD> (<N>d)` — the
parsed `last verified` month, counted from its first day — and every
other row shows `-`. `inventory` only counts discovery failures,
so `0 PASS / 0 FAIL` is its healthy state. A failing run ends
`== FAIL (N) ==` with one line per finding, `[class] path | reason`,
and exit 1. A FAIL is fixed before the next deploy. Where the fix
lives:

| FAIL class | Fix lives in |
|---|---|
| `sitemap` | the static-route list in `sitemap_xml.ex`, `STATIC_ROUTES` in `scripts/seo-audit.sh`, the router |
| `og-image` | the page's controller, the og-image map in `scripts/seo-audit.sh` |
| `jsonld` | the controllers |
| `noindex` | the noindex plugs (`SeoNoindex` for non-canonical hosts, `RouteNoindex` for routes) |
| `compare` | the page's `verified` frontmatter field in `docs/compare/`, rendered as the "Last verified" line by the compare show template (`compare_html/show.html.heex`), and the compare check in `scripts/seo-audit.sh` |

## 2. Search Console, first two weeks

- **Sitemaps**: the sitemap is submitted once. Expect 42 discovered
  and the indexed count growing from zero.
- **Pages**: read the indexed count against 42. "Crawled, currently
  not indexed" and "Discovered, currently not indexed" are normal on a
  new site for days to weeks. Nothing indexed after 14 days is a sign
  (§7).
- **Performance**: impressions, clicks, CTR by query and page. Data
  lags two days. Near zero for two to six weeks is normal.
- **The generative AI performance report**: the AEO half of the
  readout, read next to Umami's AI referrals (§4).
- **URL inspection**: inspect and request indexing once each for `/`,
  `/pricing`, `/catalog`, `/docs`. Once, not repeatedly.

**Bing Webmaster**: submit the same sitemap, use URL submission for
the key pages, expect everything to move slower than Google.

## 3. What keeps the sitemap and llms.txt current

Catalog apps, blog posts and docs pages land in the sitemap and
`/llms.txt` on their own: both files read the same loaders as the
pages do. Docs pages are URLs in the sitemap and `.md` links under
section headings in llms.txt. The docs section indexes are
sitemap-only, and `/roadmap`'s lastmod comes from its content file's
`last_updated` frontmatter
([ADR-0055](../adr/00055-feedback-github-discussions.md)). The link
summaries, the quickstart and `/llms-full.txt` derive the same way,
and drafts are excluded everywhere by the same host rule. Publishing
content needs no sitemap or llms.txt edit.

What can drift, all hand-maintained:

| Spot | What it holds | What keeps it honest |
|---|---|---|
| Static routes, three places | the router, the static list in `SitemapXML.build/4` (`sitemap_xml.ex`), `STATIC_ROUTES` in `scripts/seo-audit.sh` (the sitemap test carries a fourth copy) | a new static page needs all of them. The audit's `sitemap` check compares those two lists at the production boundary, in both directions, so a miss in either is caught. A route left out of both is invisible to the audit, the router is the only guard there |
| `/llms.txt`'s three curated spots | the header sentence (mirrors the landing hero by hand), the three automation slugs under "API & automation", the policy and guide link literals | the audit checks the file's shape and its docs parity with the sitemap. Nothing checks the header sentence |
| The audit's expected maps | `expected_ld_types` and the og-image map in `scripts/seo-audit.sh` | the settled inventory by hand. Each new page class is a deliberate edit there |
| `/about` | indexable but deliberately not in the sitemap, canonical to `/` ([ADR-0025](../adr/00025-seo-content-architecture.md)) | keep it out of the sitemap, keep the canonical |
| Docs and static URLs | no `lastmod` | nothing drifts today. Adding it is a later decision |

## 4. Analytics, weekly

Umami tracks the public pages, live since Dec 3, 2026. PostHog covers
the signed-in surface. Cloudflare's Web Analytics beacon was switched
off on Dec 3, 2026 and verified absent from every public page. The
site has no RUM, so field numbers come from Search Console (§5).

**Umami (public surface).** Pageviews per page, entry pages, referrers
and channels, including AI referrals (chatgpt.com, perplexity.ai,
claude.ai). At friends scale expect pageviews per page in single
digits per week, zero on most of the 20 docs pages in week one. The
reading that matters is which pages are read, not how many. The
catalog-to-sign-up path reads: catalog app pageview, then the
"catalog deploy clicked" event, then nothing more in Umami by design,
because `/sign-in` is untracked.

**PostHog (signed-in surface).** Count users and pageviews, not
sessions: persistence is memory, so every page load is a new session.
The sign-in-to-deploy funnel is an insight over `$pageview` by
pathname: `/onboarding` or `/` (dashboard), then
`/apps/<slug>/deploy`, then whatever the stepper lands on after a
deploy (expected `/instances/<id>`, confirm against the first real
sessions). Next to it, the "instance deploy started" trend.
"wallet topped up" stays near zero while welcome credit lasts, the
first top-up is the milestone. Sign-ups are a database fact, not a
PostHog one.

**The join.** The key is the page path. Weekly, take the top ten
Search Console pages and compare clicks with Umami views per path.

- Impressions, few clicks: a title or description problem.
- Clicks, short stay: a content problem.
- Search Console clicks and zero Umami views on the same paths over a
  day: tracking is broken or blocked. Check the script, then assume ad
  blocking.

Umami views sit above Search Console clicks because they also count
direct and AI referrals. AI referral visits in Umami against
impressions in Search Console's AI report is the AEO readout.

**The weekly review.** Twenty minutes, six numbers, one action. Run the
production audit first (`bash scripts/seo-audit.sh`, from any checkout):
its table is where the sixth number lives, and a week without a deploy
leaves the last table's ages stale:

1. Search Console clicks and impressions (7 days).
2. Umami visitors and the top five pages, docs against catalog.
3. The two CTA events, "catalog deploy clicked" and "landing get
   started clicked".
4. PostHog deploys started and topped up.
5. Search Console's Core Web Vitals report, where it has data.
6. The comparison pages' `verified` ages in the audit's table: a page
   whose verified date is older than 90 days becomes the week's one
   action item.

Read direction week over week. One action item, never more.

## 5. Speed

Field Core Web Vitals live in Search Console's Core Web Vitals
report. A site without traffic has no CrUX data, so the report fills
in once enough real visitors arrive. Act on p75 LCP above 2.5 s, CLS
above 0.1 or INP above 200 ms on mobile.

Lab numbers come from the local Lighthouse set: Lighthouse 12.8.2
through npx with `/usr/bin/chromium`, default simulated throttling,
over the six launch pages `/`, `/catalog/vikunja`, `/pricing`,
`/docs`, `/docs/help/faq`, `/blog/introducing-fluxvale`, mobile, with
`/` and `/pricing` run twice. Re-run the set after any change to
`app.js`, the fonts, the hero motion, the icons, or after a new
third-party script ships.

## 6. Comparison pages at eight weeks

The `/compare` pages' checkpoint, read once the first batch has been
live for eight weeks ([ADR-0044](../adr/00044-public-docs-surface.md)).
Tracked, never a deploy gate; the read decides whether more
comparison pages get written.

- **Search Console**: Pages filtered to `/compare/` — impressions,
  clicks, average position. Queries on the alternatives words each
  page targets ("pikapods alternatives"); impressions by query
  confirm or discard the pair hypotheses.
- **Search Console's generative AI performance report**: citations of
  the comparison pages.
- **Umami**: the AI-referral split (chatgpt.com, perplexity.ai,
  claude.ai) against total `/compare/*` pageviews, and the
  "compare get started clicked" event beside the catalog's.

## 7. Signs that trigger action

- The audit is not `all PASS` after a deploy.
- After 14 days, none of the 20 docs URLs indexed, or any URL excluded
  by noindex, blocked by robots.txt, or a 5xx.
- Any manual action or security issue in Search Console.
- Impressions landing on the wrong host (www, or an instance hostname).
- Umami shows no pageview on `/` over a day while visits arrive from
  search: the script is not rendering or is blocked.
- "instance deploy started" fires and the instance page is not
  visited.
- Search Console's Core Web Vitals report shows p75 LCP above 2.5 s,
  CLS above 0.1 or INP above 200 ms on mobile, once it has data.
- A FAIL in the audit's `sitemap` or `llms-txt` class after content
  ships.
