// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/flux_vale"
import topbar from "../vendor/topbar"
// The PostHog imports are inert until #posthog-config boots them (init
// is the network boundary) — but the ~390KB of SDK bytes ride every
// bundle, public pages included. Accepted for now; revisit at the
// esm/splitting migration or a bundle-size budget.
import "../vendor/posthog-js-tracing-headers"
import posthog from "../vendor/posthog-js"

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")

// Generic <details> dismissal (#284): native <details> only closes on a
// summary re-click; this adds the GitHub-style outside-click + Escape
// close. Escape also returns focus to the summary (APG disclosure
// pattern) when focus is inside the panel. Attach to any <details>
// host (phx-hook requires a unique DOM id) — it only flips the host's
// own `open` attribute, so it manages no DOM children and needs no
// phx-update="ignore".
const DetailsDismiss = {
  mounted() {
    this.onDocClick = event => {
      if (this.el.open && !this.el.contains(event.target)) this.el.open = false
    }
    this.onKeyDown = event => {
      if (event.key === "Escape" && this.el.open) {
        if (this.el.contains(document.activeElement)) {
          this.el.querySelector("summary")?.focus()
        }
        this.el.open = false
      }
    }
    document.addEventListener("click", this.onDocClick)
    document.addEventListener("keydown", this.onKeyDown)
  },
  destroyed() {
    document.removeEventListener("click", this.onDocClick)
    document.removeEventListener("keydown", this.onKeyDown)
  },
}

// #967: the email sign-in form's Cloudflare Turnstile widget. The
// component (FluxValeWeb.Components.Turnstile) server-renders the
// container with phx-update="ignore", the hidden cf-turnstile-response
// input inside it, and the async api.js script tag. The render below
// runs at module level rather than inside the hook's mounted(): LiveView
// hooks mount on the join patch (deps/phoenix_live_view view.ts,
// maybeAddNewHook), and the #219 WebSocket-blocked page never joins, so
// a join-gated render would leave that page's widget dead and its
// native POST tokenless. Page JavaScript runs there, and this render
// only needs the DOM and window.turnstile. The Turnstile hook exists
// for the connected transport alone: push_event can reach only hooks,
// so the server's turnstile-reset (every refused submit consumed the
// single-use token) rides it.
const turnstileWidgets = new WeakMap()

const applyGate = (state) => {
  if (state.submit) state.submit.disabled = state.input.value === ""
}

const armTurnstile = (el) => {
  const armed = turnstileWidgets.get(el)

  if (armed) {
    // The join patch morphs the server-rendered form over the DOM
    // this module armed at boot, and the morph restores the button's
    // server-rendered enabled state. Re-derive the gate from the
    // token state: no token yet means still gated.
    applyGate(armed)
    return
  }

  const state = {
    widgetId: null,
    poll: null,
    input: el.querySelector("input[name='cf-turnstile-response']"),
    submit: el.closest("form")?.querySelector("button[type='submit']"),
  }
  turnstileWidgets.set(el, state)

  // The token is single-use at siteverify: the token in the input is
  // the whole armed state, and the submit button follows it. The
  // server renders the button enabled (the no-JavaScript door, which
  // the server-side check refuses), so this only tightens while JS
  // runs.
  const setToken = (token) => {
    state.input.value = token
    applyGate(state)
  }
  setToken("")

  // The api.js tag is async: poll briefly for window.turnstile rather
  // than assume it landed.
  state.poll = setInterval(() => {
    if (!window.turnstile) return
    clearInterval(state.poll)
    state.poll = null
    state.widgetId = window.turnstile.render(el, {
      sitekey: el.dataset.sitekey,
      theme: "auto",
      callback: setToken,
      "expired-callback": () => setToken(""),
      "error-callback": () => setToken(""),
    })
  }, 50)
}

const resetTurnstile = (el) => {
  const state = turnstileWidgets.get(el)
  if (!state) return
  state.input.value = ""
  if (state.submit) state.submit.disabled = true
  if (state.widgetId !== null) window.turnstile.reset(state.widgetId)
}

const disarmTurnstile = (el) => {
  const state = turnstileWidgets.get(el)
  if (!state) return
  turnstileWidgets.delete(el)
  if (state.poll) clearInterval(state.poll)
  if (state.widgetId !== null) window.turnstile.remove(state.widgetId)
}

const Turnstile = {
  mounted() {
    // Subscribe first: handleEvent is the framework-installed
    // subscription method on the hook instance (LiveView 1.2 warns
    // when a hook object defines it instead).
    this.handleEvent("turnstile-reset", () => resetTurnstile(this.el))

    // The module-level boot arm covered the initial page. This call
    // re-gates after the join morph (the morph restores the button's
    // enabled server state) and covers a container that arrives with
    // a later patch (the connected change-email round trip back to
    // the email step). Idempotent.
    armTurnstile(this.el)
  },
  destroyed() {
    disarmTurnstile(this.el)
  },
}

// No longpoll fallback (#215 — phx.new scaffold default, not a decision):
// on a slow edge its poll cycle resurrects the socket mid-sign-out and
// LiveView's isUnloaded guard reloads /, aborting the pending /sign-in
// navigation. WebSocket-only; revisit with an upstream fix for the
// resurrect-after-disconnect race.
const liveSocket = new LiveSocket("/live", Socket, {
  params: {_csrf_token: csrfToken},
  hooks: {...colocatedHooks, DetailsDismiss, Turnstile},
})

// #219: the sign-in forms carry native POST fallbacks (action + method)
// for networks that block the WebSocket handshake. LiveView's document
// submit handler intercepts any phx-submit form unconditionally — a
// disconnected push is silently dropped — so let a flagged form submit
// natively while the socket is down. Capture phase runs before
// LiveView's listener; stopping propagation keeps the dropped push from
// ever running. Connected, LiveView owns the submit as before.
document.addEventListener(
  "submit",
  event => {
    const form = event.target
    if (!(form instanceof HTMLFormElement)) return
    if (!form.hasAttribute("data-native-fallback")) return
    if (liveSocket.isConnected()) return
    event.stopImmediatePropagation()
  },
  true,
)

// Show progress bar on live navigation and form submits
topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// connect if there are any LiveViews on the page
liveSocket.connect()

// #967: arm the widget container the initial HTML carried. On a page
// whose socket never joins (the #219 blocked-handshake fallback) the
// hook below never mounts, and this call is the one that renders the
// widget.
const turnstileEl = document.getElementById("turnstile-widget")
if (turnstileEl) armTurnstile(turnstileEl)

// In-app PostHog (ADR-0049), gated on the server-rendered hook: absent,
// nothing here runs — no init, no network. Armed, the cookieless
// posture: memory persistence and person_profiles "never" (nothing
// persists on the visitor's device — no data, no identifiers; the
// SDK's boot probes storage support with two anonymous write-and-
// immediately-remove keys, and this version has no toolbar-disable
// config to kill the second one: only advanced_disable_toolbar_metrics
// exists at 1.447.12 — it gates toolbar metrics, not the module's
// probe — while ph_toolbar_state's hash-path state rides memory
// persistence, so it dies with the tab and never touches the device),
// session recording off (replay is off at launch), autocapture on but
// element text dropped by mask_all_text ("which buttons you press",
// never surrounding copy). capture_pageview "history_change" tracks
// LiveView's pushState navigations — the SPA pageview guarantee this
// SDK version documents, so no phx:navigate listener on top (it would
// double-capture). tracing_headers marks our own origin, so same-origin
// fetch/XHR calls carry x-posthog-distinct-id/-session-id for the
// server plug to correlate backend errors to this browser session —
// the patcher covers the app's JS HTTP calls as they appear; LiveView
// itself rides the WebSocket, which the patcher does not touch.
// disable_external_dependency_loading keeps the client fully bundled:
// the SDK would otherwise fetch feature scripts (recorder, surveys,
// the tracing-headers patch) from its asset CDN at runtime — the
// tracing-headers patch is vendored beside it instead, and everything
// else is off in this posture.
// before_send is #408's client half: this app's query strings carry
// auth-boundary tokens (the invitation accept token IS the credential),
// and the server plug already strips them from its own captures — the
// client half must not ship them either. The path is the event's URL;
// the query never leaves the tab.
//
// Covered keys, enumerated by grepping the vendored dist
// (posthog-js 1.447.12): the top-level event URLs ($current_url,
// $referrer, $initial_referrer, $initial_current_url — the persistence
// layer's get_initial_props expands $initial_person_info.u into it),
// $session_entry_url (getSessionProps's set-once expansion),
// $external_click_url (autocapture's external-link clicks), the
// attr__href inside each $elements entry, the href="…" fragments
// serialized into $elements_chain, and the {r, u} pair inside
// $initial_person_info. $host, $pathname and the referring-domain
// props carry no query — safe by construction.
const URL_PROPS = new Set([
  "$current_url",
  "$referrer",
  "$initial_referrer",
  "$initial_current_url",
  "$session_entry_url",
  "$external_click_url",
  "attr__href",
  "r",
  "u",
])

const stripQuery = (url) => {
  const at = url.indexOf("?")
  return at === -1 ? url : url.slice(0, at)
}

// Depth-first: wherever a URL-bearing key nests (top-level props, the
// $initial_person_info pair, $elements entries), its string value loses
// the query. $elements_chain is serialized, not structured — its
// href="…" fragments get the same treatment in place.
const stripUrlQueries = (event) => {
  const props = event?.properties
  if (!props) return event

  const chain = props["$elements_chain"]
  if (typeof chain === "string") {
    props["$elements_chain"] = chain.replace(/href="([^"]*)"/g, (_, value) => `href="${stripQuery(value)}"`)
  }

  const walk = (node) => {
    for (const [key, item] of Object.entries(node)) {
      if (typeof item === "string") {
        if (URL_PROPS.has(key)) node[key] = stripQuery(item)
      } else if (item && typeof item === "object") {
        walk(item)
      }
    }
  }
  walk(props)

  return event
}

const analyticsConfig = document.getElementById("posthog-config")

if (analyticsConfig) {
  const distinctId = analyticsConfig.getAttribute("data-distinct-id")

  posthog.init(analyticsConfig.getAttribute("data-api-key"), {
    api_host: analyticsConfig.getAttribute("data-api-host"),
    persistence: "memory",
    person_profiles: "never",
    // No flags at launch (ADR-0049's posture: analytics only — no
    // replay, surveys, or toolbar, all of which hang off /flags). The
    // flags request is also a leak channel before_send cannot reach:
    // its person_properties carry the session's $initial_current_url,
    // and the version's URL masking misses a bare non-allowlisted param
    // (traced: Nl's allowlist loop falls through unmasked), so the
    // invitation token would ride /flags verbatim. The request dies
    // with the feature; autocapture and pageviews run on local config.
    advanced_disable_flags: true,
    disable_session_recording: true,
    disable_external_dependency_loading: true,
    autocapture: true,
    mask_all_text: true,
    capture_pageview: "history_change",
    tracing_headers: [window.location.hostname],
    before_send: stripUrlQueries,
    // Server-known identity (the hook's data-distinct-id): the
    // documented bootstrapping shape. Absent — anonymous surfaces —
    // no identity at all.
    ...(distinctId ? {bootstrap: {distinctID: distinctId, isIdentifiedID: true}} : {}),
  })
}

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", _e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}

