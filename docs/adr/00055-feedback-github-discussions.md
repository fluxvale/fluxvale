# ADR-0055: Feedback moves to GitHub Discussions — the board hides, the roadmap goes hand-written

**Status**: Accepted
**Date**: 2026-12-04

**Context**: [ADR-0026](00026-feedback-board.md) built the in-app feedback
board on a paying-customers-write gate: public read, gated write, the gate
doubling as spam protection. Production has run the board since launch and
it is empty — the write gate keeps out exactly the people feedback needs.
Feedback is for everyone, so the gate's premise is wrong, and an empty
in-app board reads as an abandoned product. GitHub Discussions on this
public repo (`fluxvale/fluxvale`) gives feedback a home that exists today,
with accounts people already have, moderation tools GitHub maintains, and
zero code of ours to run.

Terence decided on Dec 4, 2026: feedback moves to GitHub Discussions, the
board hides, `/roadmap` becomes a hand-written page. The board's code
stays — a post-launch cleanup removes it; hiding it now is reversible and
cheap, deleting it mid-launch is neither.

**Decision**:

1. **Feedback lives in GitHub Discussions** at
   `https://github.com/fluxvale/fluxvale/discussions`, open to everyone —
   the paying-customer write gate goes with the board. The live category
   set, organized by the owner on Dec 4, 2026, is four categories:
   Announcements (updates from maintainers), Ideas / Suggestions (share
   ideas for new features or apps in the catalog), Product Feedback, and
   Q&A (answerable) — GitHub's defaults are gone, and the set is the
   owner's to edit. A pinned welcome post naming the doors goes up at
   release, after the links to it exist.
2. **The board hides behind redirects, its code stays.** `/feedback` and
   `/feedback/new` answer **301** to the Discussions URL;
   `/feedback/:slug` answers **410 Gone** (a post URL has no off-site
   equivalent to point at). The routes keep their exact paths because the
   board's modules reference `~p"/feedback…"` — verified routes compile
   against the router. Dormant until the cleanup: the controller, HTML,
   LiveViews, context, tables, seeds, and the status-change mail's
   `/feedback/:slug` links (dormant by construction — prod has zero
   posts and the composer is unreachable).
3. **The header keeps its Feedback link**, pointed at Discussions (both
   chrome shapes and the mobile fold); the moderation console's link to
   the public board goes. The footer's Resources column gains a Roadmap
   row.
4. **`/roadmap` is a hand-written content page** — `docs/roadmap.md` at
   the repo root is the single source of truth, synced to priv by the
   ADR-0044 channel, boot-compiled like the blog and docs lanes. Three
   bullet lists (Shipping next, Exploring, Recently shipped), **no dates
   in any list**, and a `last_updated` frontmatter date that is
   maintenance metadata for the sitemap's lastmod, never visitor copy.
   The page claims only what is proven live on production; shipped items
   join by one-line edits.
5. **Every board-facing check follows the same cut**: platform tests
   replace the route-driven board suite with redirect-contract tests,
   the e2e block asserts the redirects plus the new page, and
   `scripts/seo-audit.sh` drops the board from the indexable, noindex,
   and og-image sets. The sitemap loses every board URL; the roadmap row
   keeps a lastmod, now from the frontmatter.

**Rejected alternatives**:

- **Keeping the in-app board, gate removed.** Anyone-write reopens the
  spam path ADR-0026's gate solved structurally, and the board still
  starts empty — the abandonment signal stays.
- **Deleting the board's code in this slice.** One PR would carry the
  routes, links, sitemap, checks, plus five migrations' worth of table
  drops, context removal, and console surgery. The cleanup separates the
  reversible hide from the irreversible delete, and the redirect
  contract holds either way.
- **A GitHub-generated roadmap** (projects board, milestones API). It
  needs dates or board state to be honest, and it couples the site's
  SEO surface to a third party's rendering. Three hand-written lists
  with no dates say exactly what is true.
- **410 for everything.** `/feedback` is linked from the header on
  every page; sending regular visitors to a tombstone when a working
  Discussions home exists wastes the one redirect the cut allows.
  Post URLs get the 410 — nothing off-site to point at.

**Consequences**:

- Dormant board code (controller, HTML, LiveViews, mail links) until the
  post-launch cleanup — tracked, not forgotten; the cleanup decides
  whether the whole mail path dies with the tables.
- The redirect contract (301 / 301 / 410) is pinned by tests and by the
  production proof in issue #980's Done-when.
- The roadmap's editing rule: edit `docs/roadmap.md` only, keep the
  three headings, plain punctuation, no dates in the lists, bump
  `last_updated` with each content edit, run `mix content.sync`.
- `llms.txt` and `robots.txt` never named the board or the roadmap;
  nothing changes there by construction.
- The docs' FAQ and account pages name Discussions; their links carry
  the same URL this ADR fixes.
