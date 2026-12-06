# ADR-0044: Content home — `docs/public` + `docs/blog` source, synced priv copies, `/docs` SSR pages

**Status**: Accepted
**Date**: 2026-11-07

**Context**: the product ships with real behavior and no user-facing
docs. [ADR-0017](00017-docs-home-adr-scope.md) settled where
*engineering* docs live (`docs/`, this tree) and
[ADR-00025](00025-seo-content-architecture.md) settled the blog's shape
(markdown in the app's priv, boot-compiled, SSR, frontmatter linted by
a mix task). User documentation needs the same discipline — authored
as PRs, versioned, previewed, CI-gated — and no page may ever leak the
engineering tree (ADRs, pricing notes, runbooks) onto the public site.
Two content lanes with one grammar (markdown + frontmatter,
boot-compiled, persistent_term reads) argue for one home and one pull
mechanism rather than two.

**Decision**:

1. **The content home is `docs/` at the repo root, with exactly two
   servable subtrees.**
   - `docs/public/` — the user-facing docs, one markdown file per
     page, organized one directory per section (`getting-started/`,
     `guides/`, `automation/`, `help/`), served at `/docs`.
   - `docs/blog/` — the blog's posts, moved verbatim (git mv, history
     preserved) from `apps/platform/priv/content/blog/` ([ADR-00025](00025-seo-content-architecture.md)
     §1's original location; URLs, slugs, frontmatter, and the feed
     are unchanged — [ADR-00025](00025-seo-content-architecture.md)'s URL guarantees hold).
   **Hard boundary**: these two subtrees are the ONLY paths from
   `docs/` to the public site. The rest of the tree (ADRs, pricing
   calibration, runbooks, screenshots) has no route into the serving
   layer — structurally, not conventionally (see §6).
2. **A sync step copies both subtrees into the app's priv** —
   `scripts/sync-content.sh`, exposed as the `mix content.sync` alias:
   `docs/public/**` → `apps/platform/priv/content/docs/` and
   `docs/blog/**` → `apps/platform/priv/content/blog/`, wired
   everywhere the loaders' priv content must be fresh: the
   `test`/`coveralls.json`/`setup` alias chains, the CI release-image
   job and e2e bootstrap (both docker-build with
   `context=apps/platform`, so the gitignored priv copies are staged
   before the build), and the Tiltfile (`tilt up` runs the sync;
   live_update's priv sync carries later re-runs into the container).
   Both priv copies are gitignored — one source of truth per tree.
3. **The loaders keep reading priv; semantics unchanged.**
   `FluxVale.Blog` keeps its exact loader/lint/post shape ([ADR-00025](00025-seo-content-architecture.md)
   §1) reading `priv/content/blog`; the new `FluxVale.Docs` mirrors
   it (`Docs.Lint` validates, `Docs.Loader` lints + renders once
   through mdex and publishes to `:persistent_term` at boot, before
   the supervision tree starts — a bad page stops the boot, never
   serves half-parsed; `Docs.Page` is the compiled shape;
   `Docs.Sections` is the fixed section list shared by lint and web).
   Dev hot reload rides the blog's flag pattern
   (`:docs_hot_reload`). The shared markdown mechanics (frontmatter
   split, mdex render options) live in `FluxVale.Markdown` — two
   content lanes, one markdown grammar.
4. **Both lints target the SOURCE trees.** `mix blog.lint` and
   `mix docs.lint` default to `docs/blog/` and `docs/public/`
   respectively (resolved from the app dir), running side by side in
   `mix ci`. `docs.lint` enforces the docs' shape: every regular file
   under `docs/public` must be a `.md` page living directly inside a
   known section directory — no root-level files, no nested
   directories, no non-markdown, no unknown sections — plus the
   frontmatter rules (`title`, `description`, `order`, `slug`
   required; types checked; slug format and stem match; unknown-field
   rejection). The blog's rules are unchanged. The loaders re-check
   the priv copies at boot, so invalid content cannot deploy either.
5. **Docs routes**: `/docs` (index), `/docs/:section` (section page),
   `/docs/:section/:slug` (page) — plain controller + HEEx on the
   `:public_seo` pipeline like the blog (crawlers get the full
   document, zero JS), a sectioned sidebar on the section and page
   templates, the same design system, and a `Docs` link in the site
   footer. Blog routes, URLs, feed, and draft policy are untouched.
6. **Why the boundary holds**: the sync copies exactly the two
   subtrees; the loaders read exactly the two fixed priv paths; the
   lint rejects anything in `docs/public` that is not a conforming
   page (and `blog.lint` the blog tree). An internal doc reaches the
   public site only by being deliberately moved into one of the two
   servable subtrees under conforming frontmatter.

**Rejected alternatives**:

- **Authoring directly in the app's priv** (the blog's original
  shape) — splits content authorship away from `docs/`, and the
  convenience buys a worse failure mode: the same directory tree
  would hold user-facing pages one `mv` away from internal
  engineering docs. The `docs/` source + fixed sync keeps the
  boundary structural, not conventional, for BOTH lanes.
- **A static-site generator or docs framework (Docusaurus &co.)** — a
  second publishing pipeline, a Node toolchain the platform app
  deliberately lacks (AGENTS.md), and a second design system to keep
  in step. The blog already proved the in-app lane.
- **Serving `docs/` directly with an allowlist** — an allowlist is a
  policy that can be mis-edited; the copy is a structural guarantee.
- **Pointing the blog loader straight at `docs/blog`** (no sync) —
  the release image must carry content inside the OTP release
  ([ADR-00025](00025-seo-content-architecture.md) §1: "posts are files inside the release"), the build
  context is `apps/platform`, and unifying on one pull channel keeps
  one wiring story for tests, Tilt, e2e, and the deploy image.

**Deliberate follow-ups** (not this ADR's scope): docs URLs in
`sitemap.xml` (evergreen pages have no honest `lastmod` — the sitemap
entry needs its own semantics), per-page OG images, and a possible
future migration of `/guides/sign-in-with-pocket-id` into
`docs/public` (cross-linked for now, never mirrored — [ADR-0017](00017-docs-home-adr-scope.md)'s
rule).

## Amendment 1 — 2026-11-22

#881 made the #810 link-columns footer the single public footer (one
definition, `Layouts.public_footer/1`, rendered by every
unauthenticated surface). The approved taxonomy (Product / Resources /
Legal) carries no Docs link, so §5's "a `Docs` link in the site
footer" is superseded: `/docs` stays reachable from the landing's
header and `sitemap.xml`, and re-adding it to the Resources column
would be a one-line change on the one definition.

## Amendment 2 — 2026-12-04

#993 landed the deliberate follow-up named above: the
sign-in-with-Pocket ID guide moved into `docs/public/guides/` as a
docs page, cross-linked with the SSO page (never mirrored,
[ADR-0017](00017-docs-home-adr-scope.md)'s rule), and the old
`/guides/sign-in-with-pocket-id` address answers a permanent 301 to
the docs page. The same change carries the footer realization the
owner directed the same day: the Resources column links `/docs`
again, where Amendment 1 left it out, and the Guides link is gone.
## Amendment 3 — 2026-12-04

The content home gains a third servable subtree: `docs/compare/`, the
comparison pages (#992), served at `/compare`. Same grammar as the
other two trees — markdown plus frontmatter, authored in the repo
root, synced into priv by the same `scripts/sync-content.sh`
(`docs/compare` → `apps/platform/priv/content/compare`, a third
`sync_tree` call), boot-compiled to `:persistent_term` by
`FluxVale.Compare.Loader.load!()` beside the blog and docs loads, with
frontmatter and body shape linted by `mix compare.lint` in `mix ci`
(the task targets the source tree like `blog.lint` and `docs.lint`)
and the boot load as the deploy backstop. The loader reads exactly
`apps/platform/priv/content/compare`; the boundary argument of §6
extends unchanged — an internal doc reaches `/compare` only by being
moved into this subtree under conforming frontmatter. Comparisons are
site content, not docs corpus: they never join `/llms-full.txt`
(§3's rule stands — the docs corpus remains exactly the two trees it
lists; the "exactly two servable subtrees" wording of §1 is widened to
three by this amendment, the reason being that comparison pages share
the content lane's machinery wholesale while carrying their own shape
rules, so a third tree beats a second grammar).

## Amendment 4 — 2026-12-07

#1024 removed the "Other alternatives" section from every comparison
page. Each page covers FluxVale and its one competitor and nothing
else. The lint changes with the content: the required H2 list loses
"Other <competitor> alternatives", and the optional sections now sit
between "Which one fits" and the FAQ heading ("Frequently asked
questions"). Two rejections join the lint. An H2 ending in
"alternatives" fails with its own message. Every outbound link in the
body and the FAQ answers, and every `sources` url, must sit on
fluxvale.com or the competitor's own domain, subdomains included. The
reason is the pages' own job: each exists to rank for one comparison,
FluxVale against one competitor, so no page names or promotes a third
product.
