# The OG card family

One 1200x630 card per shared page (#962), on the site's dark tokens
(`docs/design-system.md`): the brand mark, the FLUXVALE wordmark as
the one eyebrow line, the page's title in Instrument Serif, its meta
description in Geist. The rule they follow lives in
`FluxValeWeb.OgImages`: 1200x630 PNG, at most 300 KB, pinned by
`test/flux_vale_web/og_images_test.exs`.

## How they were made

A zero-dependency recipe: one HTML file per card with `@font-face`
pointing at the shipped woff2 files in `priv/static/fonts/`, rendered
with headless Chromium:

```sh
chromium --headless=new --screenshot=card.png --window-size=1200,630 \
  --force-device-scale-factor=1 --virtual-time-budget=3000 --hide-scrollbars \
  card.html
```

The HTML files and the loop are scratch and do not live in the repo
(the no-bespoke-scripts rule, #510).

## Regenerating

A card's text is its page's title and meta description, verbatim. A
changed title or description means a regenerated card: re-render the
card from the new copy and replace the PNG here. The contract test
pins the family's file list, so a new or renamed page is a new card
plus a declaration in its controller, never a stray file.
