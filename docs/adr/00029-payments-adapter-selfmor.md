# ADR-0029: Payments — adapter architecture; direct processing via pluggable providers

**Status**: Accepted (amended — see Amendments 1–7)
**Date**: 2026-09-01

**Context**: v1 used Dodo Payments (checkout + Standard Webhooks). OQ #4
asked: keep or switch? Research settled it: Dodo, Paddle, Lemon Squeezy,
FastSpring — every "we handle taxes" product is a **merchant of record**, and
MoRs refuse or purge **hosting** as a category (stored customer content puts
DMCA/abuse liability on them). So FluxVale must be its own merchant of
record with a direct processor. Stripe is the first implementation.

**Decision**:

1. **Adapter architecture**: a `PaymentProvider` behaviour
   (`create_checkout/2`, `verify_webhook/2`, `fetch_payment/1`) with
   pluggable implementations (`Providers.Stripe` first; v1's Dodo code kept
   as the reference port). One active provider via config; per-provider
   webhook routes. Switching providers never touches the wallet.
2. **The ledger side was already provider-agnostic** — idempotency keys from
   payment IDs, append-only ledger, webhook → verify (constant-time,
   replay-window) → post once — all of that survives
   ([ADR-00028](00028-flat-rate-pricing.md)); only the signature scheme
   lives inside the adapter.
3. **Self-MoR obligations, accepted**: EU VAT (Stripe Tax; classify prepaid
   credits under voucher rules — launch-gate item, OQ #2), fraud/chargebacks
   (structurally mitigated: small prepaid amounts, no recurring billing,
   access gating), and a real refund policy.

**Resolves**: OQ #4. **Amends**: ADR-00028's Dodo reference (further amended: Xendit per Am. 1, HitPay per Am. 2).

## Amendment 1 (2026-09-01)

**Stripe is out — the entity is Philippine.** FLUXVALE INFORMATION SOLUTIONS
OPC (one-person corporation, Philippines) cannot open a Stripe account
(PH is not on Stripe's supported-countries list). **Xendit is the first
implementation** (established SEA infrastructure; hosted Invoice checkout
mapping 1:1 to `create_checkout`; callbacks verified via the
`x-callback-token` shared secret — constant-time compare, same discipline).
**Alternatives recorded**: HitPay (SME pricing), PayRex (PH-native,
API-first) — the adapter makes this a one-module swap.

**Self-MoR obligations, corrected**: the original EU-VAT/Stripe-Tax framing
assumed a EU entity — replaced by Philippine tax treatment of exported
digital services (zero-rating with documentation is the likely shape) plus
the prepaid-credits classification; still a launch-gate advisor item
(OQ #2). Currency: prices display in USD (credits = US cents); Xendit card
checkout in USD; settlement in PHP.

## Amendment 2 (2026-09-18)

**HitPay is the first implementation** — account approved (HitPay
approached us inbound; onboarded against a v1 demo), relationship
established. Xendit never shipped; it drops to recorded alternative.
Adapter architecture untouched: gateway migration stays a one-module
swap, and per-provider webhook routes + the provider-agnostic ledger
keep multiple concurrent gateways open if a concrete need ever appears
(maintainer requirement). Checkout/webhook mapping and HitPay's
signature scheme land in `Providers.HitPay` at M6 — same
constant-time verification discipline. USD display pricing carries
over; settlement currency re-confirmed at M6 (Am. 1's PHP settlement
was Xendit-specific).

## Amendment 3 (2026-10-02): Cross-border VAT concretized — registrations are launch gates

**Trigger**: a US micro-SaaS operator with zero UK/EU presence got an
HMRC "nudge" letter for uncollected UK VAT on B2C subscriptions — the
self-MoR exposure this ADR accepted, showing up on someone else's
doorstep. Research (2026-10-02) produced the map; the maintainer set
the gates.

**The rule**: B2C digital services are taxed where the *customer* is —
entity, bank, staff are irrelevant. B2B sales to VAT-registered
customers are reverse-charge (customer self-accounts) — no registration
duty. Our zero-ops audience skews consumer → day-one exposure in every
market we charge.

- **UK — £0 threshold** for non-established sellers (post-Brexit):
  register as a NETP via HMRC's online VAT registration (VAT1 —
  VAT1A is NI goods distance-selling, not this), 20% on consumer
  sales, quarterly returns.
- **EU — €0 threshold** for non-EU sellers, nominally per member
  state; the **non-Union OSS** collapses it — one registration
  (Ireland presumed) + one quarterly return covers all 27, each
  customer's country rate.
- **Rest of world — threshold-gated**: TH THB 1.8M, AU A$75k, CA
  C$30k, JP ¥10M, NO NOK 50k, US per-state economic nexus (~$100k;
  SaaS taxability varies — state-level totals needed, country totals
  can't see it). Watchlist; register on approach. Revenue by
  billing country (US: by state) from gate 3's persisted fields is
  the whole monitoring mechanism.
- **PH (Am. 1's item, stands)**: exported services zero-rated VAT
  with documentation — RR 9-2021's conditions are a buyer outside
  PH, payment in acceptable foreign currency, and accounting under
  BSP rules. Checkout location evidence is one input, not the
  whole proof.

**Gates — blockers before the first real charge** (decided 2026-10-02;
M6's test-mode checkout is exempt, production charges are not):

1. UK NETP + EU OSS registrations live.
2. Checkout tax layer (HitPay has no Stripe-Tax equivalent — we own
   it): billing country (US: billing state), customer type, VAT
   number (B2B → reverse-charge), **two non-contradictory location
   proofs** (billing address + IP — the OSS evidence requirement),
   consumer prices carrying the customer's country rate.
3. Quarterly per-country tax summaries emittable from the ledger —
   rows must persist gate 2's billing country and applied rate so a
   return is a query, not a reconstruction (the M5 schema inherits
   this commitment).
4. PH zero-rating evidence complete for production charges —
   foreign-currency payment records and BSP-rule accounting per
   RR 9-2021 (settlement currency, Am. 2's open M6 item, must fit
   this).

**Still advisor items (OQ #4)**: OSS member state, prepaid-credit
voucher classification (single-purpose = VAT at purchase,
multi-purpose = at redemption — shifts *when*, not *whether*), PH
zero-rating evidence shape (what satisfies RR 9-2021's BSP
accounting), DIY vs agent filings (Taxually/Marosa/Fonoa class,
~€100–300/jurisdiction/yr).

## Amendment 4 (2026-10-16): gate 3's ledger fields land at M6; settlement confirmed

**Gate 3 landed at M6, not M5 — the deferral resolved.** Ledger charge
rows persist the checkout tax layer's facts — `billing_country` (US
rows: `billing_state`), the applied rate in basis points, the collected
`tax_cents`, and the B2B reverse-charge marker — carried from the
top-up at credit time; refunds copy them onto the compensating debit.
History stays null (append-only, no backfill). The quarterly summaries
are per-country queries (US: per-state, reverse-charge kept separate)
over those fields — each sums the collected tax over the period, net of
reversals, never re-deriving — never a new table.

**Settlement (Am. 2's open M6 item): charges are USD; HitPay settles
PHP, auto-converted at the transaction-time exchange rate** — gate 4's
foreign-currency requirement. The conversion evidence lives in HitPay's
own settlement records, not our ledger.

## Amendment 5 (2026-11-04)

Public-vocabulary pass: this ADR's title (and its index row) was renamed — the
original named an MoR evaluation outcome. The decision record is unchanged.
FluxVale is a managed cloud platform for open-source applications (see
`/policies/terms`); the payments architecture — adapter, direct processing,
per-provider webhooks — is exactly as decided and amended above.

## Amendment 6 (2026-11-03): Polar as second provider — the MoR lane, adapter unchanged

**Trigger**: the org went live on Polar (polar.sh) — wallet top-ups
move to Polar's hosted checkout (#377).

**Decision**: `Providers.Polar` is the second provider implementation
behind the unchanged `PaymentProvider` behaviour — the provider switch
stays a one-module config swap, wallet and ledger untouched. The
original decision rejected MoR products for the *hosting* category;
that rejection stands. The org's Nov 2026 direction adds Polar as
Merchant of Record for **wallet top-ups** — small prepaid amounts, the
exposure Decision 3 already judged structurally mitigated — and the
self-MoR obligations on the existing provider are unaffected. HitPay
stays configured: one config flip away.

**MoR split — the ledger stays the book of record.** Polar is MoR for
sales-tax collection and remittal on its checkouts; FluxVale's own
checkout tax layer and the ledger facts (Am. 3/Am. 4) remain the books
of record. The Polar top-up product ("FluxVale Credits") is a one-time
custom-amount USD price created `tax_behavior: inclusive`, so the
buyer pays exactly FluxVale's computed gross and the credit guard
holds; the paid-order mapping uses Polar's `subtotal_amount`
(pre-discount, pre-tax — exactly the amount FluxVale set), never
`total_amount`. Buyer-entered discount codes are off by default
(`allow_discount_codes: false`) precisely because the mapping is
pre-discount — a code can never short the credit, and conversely a
discounted charge must never credit full gross.

**Payment identity converges on the Polar checkout session id**:
`payment_request_id`, `payment_id`, and the ledger idempotency key
`polar:<checkout_id>` on both the webhook path (`order.paid` →
`checkout_id`) and the reconcile path (`fetch_payment`) — one
identity, no double credit.

**Verification is sandbox-first** — Polar's sandbox is a separate
environment with its own token. The active-provider flip is gated on a
no-real-charge staging e2e (100% discount code) and is an env/config
change only.

## Amendment 7 (2026-11-17): saved payment methods + off-session charges join the adapter (#829)

**Trigger**: auto-recharge (#829) — when a wallet dips below the
org's threshold, the platform charges a saved payment method so
instances keep running instead of hitting the zero-balance gate.
Research (docs.hitpayapp.com + Polar's 2026-10 OpenAPI, 2026-11-17):
both providers could do it — Polar via methods saved through the
customer portal (`customer-sessions` → `customer_portal_url`,
redirect-only — no JS SDK) charged off-session by draft
`POST /v1/orders/` + `finalize` (synchronous; org flag
`off_session_charges_enabled`); HitPay via `save_payment_method=true`
billing sessions + `POST /v1/charge/recurring-billing/{id}`
(variable amount, synchronous; PH recurring methods: cards,
ShopeePay, TnG, ZaloPay — GCash fixed-cycle only; no documented
charge idempotency, so one POST per attempt, ever).

**Decision (owner's GO, 2026-11-17 — Polar exclusively)**: HitPay is
out going forward (MoR preferred so country-by-country tax compliance
is Polar's obligation, not ours); the HitPay capability above stays
archived here, the adapter's sunset is a separate lane, and the
existing `Providers.HitPay` module is untouched. The
`PaymentProvider` behaviour grows four callbacks —
`create_billing_session/2`, `list_payment_methods/1`,
`create_draft_charge/3`, `finalize_charge/2` — each with a default
clause answering `{:error, :unsupported}` so **Polar is the only
implementation**; the defaults keep the architecture
provider-agnostic without building a second lane nothing will use.
The draft/finalize split persists the draft order id on the row
BEFORE the charge trigger, making every crash window recoverable
and every unknown outcome reconcilable without ever re-driving a
charge. **The attempt IS a top-up**:
auto-recharge creates `Topup` rows (`origin: :auto`) completed
through the unchanged `CompleteTopup` seam — no second posting path,
the ledger invariants and integer-money discipline untouched. Consent
is per-org and owner-role-only: opt-in enable with threshold, amount,
daily caps, consecutive-failure auto-disable ([#829](https://github.com/fluxvale/fluxvale/issues/829) owns the model).

**Sequencing (owner, same day)**: Polar's off-session charges are
preview + paid-plan-only (Pro $20/mo unlocks the org flag); the owner
upgrades to Pro only AFTER launch. So **launch ships the reminder
lane** — low balance → email with a one-click, amount-prefilled
top-up link; no stored credentials, nothing off-session — and the
charge lane ships staged behind a platform config gate
(`charge_mode`, default false): arming `:auto` is its own explicit
owner consent (saved method + confirmed caps), never implied by a
reminder opt-in. Activation is the config flip plus the API evidence
check (`GET /v1/organizations/{id}` →
`feature_settings.off_session_charges_enabled: true`). Nothing here
changes Am. 6's MoR split: Polar's saved methods are Polar's vault;
we store provider-scoped references only.

## Amendment 8 (2026-12-09): the API version pin (#1036)

**Trigger**: Polar versions its API quarterly. Requests without a
`Polar-Version` header ride the Current version, and each quarterly
release makes a new version Current while removing the one two
releases back — 2026-04 is removed at the January 2027 flip (Polar's
changelog dates it January 1; their announcement says January 11 —
plan to the earlier). The adapter sent no version header.

**Decision**: every outgoing request pins `Polar-Version: 2026-10` —
the version the integration already rides (Current since 2026-10-01),
so the pin changes nothing today and only freezes the contract against
the January flip. The webhook endpoints' dashboard `api_version`
(2026-10 at provisioning) is the owner's to verify separately — it
does not follow the API client.

**Revisit trigger**: each Polar quarterly release. 2026-10 is removed
at the April 2027 release, so the pin must move before that; the
2027-01 diff is verified non-breaking for our surface in #1036's plan
(checkout `products` list already sent, no events ingestion, fields we
read survive).
