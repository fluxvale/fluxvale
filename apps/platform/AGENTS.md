This is a web application written using the Phoenix web framework.

## FluxVale conventions (this repo's rules — they win over generic guidance below)

- OTP app `:flux_vale` (modules `FluxVale`/`FluxValeWeb`), directory
  `apps/platform`. Generate under the product name, then rename the
  directory; databases are `flux_vale_{dev,test}`. No root-level deps.
- **Generators first** (phx.new/igniter/Ash installers). Hand-written
  glue stays minimal and carries a comment saying why (see the
  admin-gate pipelines in the router).
- **Domain layout**: `lib/flux_vale/contexts/<domain>.ex`, resources
  under `contexts/<domain>/resources/`, shared types under
  `contexts/<domain>/types/` — the `Types` namespace keeps
  non-resources from reading as resources.
- **Exact version pins for every Hex dep** — `"x.y.z"` in `mix.exs`,
  never `"~> x.y"`: floating deps resolve differently between machines
  and days; bumps to behavior-bearing libraries (auth, policies, the
  CI-gating linter) are deliberate diffs, never `deps.update` side
  effects. GitHub deps pin by tag. To bump: change the requirement,
  `mix deps.update <dep>`, `mix ci`.
- **No `import` in `lib/` unless the library instructs it** — calls
  are alias-qualified (`Ash.Changeset.for_create(…)`), never bare
  names. Sanctioned exceptions: macros that can't be qualified, the
  `use` surface (`use FluxValeWeb, :live_view` and friends),
  router/telemetry DSLs; resource/domain DSL bodies are their own
  language, not imports. **Tests are exempt** — readability
  (`TestSupport.*` helpers).
- **Domain operations**: one verb-named module per operation under
  `contexts/<domain>/operations/`
  (`FluxVale.Identity.Operations.RequestAuthCode`) with a `call/…`
  entrypoint, exposed via `defdelegate … as: :call` — the domain is
  the public seam; operations are never called directly. Each
  operation owns its constants and private helpers outright — if two
  share one, the boundary is wrong. Tests mirror:
  `operations/<op>_test.exs`, shared helpers
  in `test/support/` (credo-exempt by config).
- **Policy checks**: `lib/flux_vale/checks/` as
  `FluxVale.Checks.Actor<Assertion>` (e.g. `ActorIsPlatformAdmin`) —
  the Ash policy guide's grammar for actor questions. Policy checks and plug-land predicates for the same question share
  one module — the check delegates to the `*_?` predicate — so the
  notion cannot fork. A helper two checks share lives beside them as
  a plain (non-check) module in the same directory —
  `Checks.OrgInPlay`, the wallet gates' org resolver — the same
  boundary rule at one remove.
- **Ash authorization is on by default** — reads *and* generic actions
  run policies unless `authorize?: false`; no opt-in flag. A no-actor
  or non-admin call is `Forbidden`; bootstrap paths (seeds, test
  preconditions) pass `authorize?: false` explicitly with a comment
  why. An action's `run` receives `context.actor` /
  `context.authorize?` and nested calls propagate both —
  `get_by_email(email, actor: context.actor, authorize?:
  context.authorize?)` — never hard-code either (v1's bypasses,
  fixed on port, #23). Ground truth for default-semantics questions:
  `deps/ash/lib/ash/actions/*.ex`, or probe via `MIX_ENV=test mix run
  <script>.exs` (script file, never `-e` — see the fluxvale-pr-drift
  skill).
- Health contract: `GET /health` = dependency-free liveness +
  `{status, version}`, `version` = `sha-<BUILD_SHA>` (the deploy
  pipeline greps it). `GET /health/ready` = DB readiness
  (`SELECT 1`) → 503 `unhealthy`. Never add dependency checks to
  `/health`.
- Tests **own their preconditions**: capture-and-restore global state
  via `on_exit` (see `stub_build_sha/1` in the health controller
  tests). No test-only backdoors. ExUnit cannot simulate "DB down"
  (DBConnection reconnects by design) — outages are validated at the
  cluster level.
- **Test data goes through actions** — setup builds records via the
  resource's actions (`authorize?: false` for preconditions, mirroring
  seeds), so the suite fails loudly when the create contract changes.
  `Ash.seed!` only for states actions can't produce (e.g. expired
  token rows, #23 janitor tests) or bulk volume — each call commented
  with which. Never `Repo.insert` raw structs. Factories, if ever
  added, are plain functions in `test/support/fixtures.ex` wrapping
  actions — never bypassing them.
- **Concurrent local suites need their own DB** (#241): a sandbox
  transaction still sees rows *committed* outside it, so two `mix
  test` runs sharing `flux_vale_test` break each other's
  exactly-one-cluster invariant mid-run ("multiple clusters" flakes).
  Run lanes with `MIX_TEST_PARTITION=<lane> mix test` — the config
  appends it to the DB name. Serialized runs don't help (committed
  rows ignore `--max-cases`); the concurrency tests sweep their
  committed rows before/after themselves so strands self-heal.
- Decisions accepted-with-rationale get a comment naming the trigger
  that revisits them (see the Postgres TLS stance in
  `config/runtime.exs`).
- **Coverage is 100% by exclusion, not luck** (#86): every relevant
  line is either tested or explicitly excluded — `coveralls-ignore`
  blocks for unreachable/defensive regions (each comment names why the
  path can't run in a test), `custom_stop_words` in `coveralls.json`
  for the repetitive HTTP error arms, `skip_files` for framework
  boilerplate. New uncovered lines in a diff are a finding: test the
  path or justify the exclusion. If a "can't test" block later becomes
  testable, the test wins.
- **A user-visible PR carries screenshots** (owner convention, Oct 29
  2026): captures in the PR body — before/after where feasible, light
  and dark where the surface has both. Open the PR first, commit the
  images on the PR branch under `docs/screenshots/<pr-number>/`, then
  embed them with ABSOLUTE raw URLs pinned to the head branch:
  `![caption](https://github.com/fluxvale/fluxvale/raw/refs/heads/<branch>/docs/screenshots/<pr>/file.png)`
  — relative paths do not render in PR bodies at all (learned on #316).
  The embeds must RENDER in the description; captures committed to the
  branch but not embedded do not satisfy the rule. Post-merge the PA's
  audit flips the URLs to `raw/main` so they survive branch deletion.
  Tooling: the ONE canonical capture tool,
  `apps/e2e/capture.mjs` — URL, viewport, theme, auth token, settle,
  click-through steps, output dir (`node apps/e2e/capture.mjs
  --help`; Playwright; `npm install` + `npx playwright install
  chromium` in `apps/e2e`, local dev server). One-off capture scratch
  NEVER merges — per-surface route lists and bespoke scripts live
  outside the repo (e.g. /tmp/opencode, swept at lane close); the
  scratch class this rule retires regrew 19 dead scripts in 4 days
  (#510). Never capture a secret — mask key fields (`--mask`).
  - **GIF when the change is motion** (owner rule, Oct 29 2026):
    transitions, hover/focus states, toasts, spinners, animated
    reveals — a short GIF rides the stills in the same folder, embedded
    the same way. Mechanics: Playwright `recordVideo` → webm, then
    `ffmpeg -i in.webm -vf "fps=12,scale=720:-1:flags=lanczos" out.gif`;
    under ~15s and a few MB, trimmed to the motion, cropped to the
    element where practical, light+dark where the motion differs.
    Stills stay the default — static layout needs no animation. A
    motion-change PR with only stills is an incomplete capture.
  - **Two sanctioned exceptions** to the no-vendor-src and
    no-inline-script JS rules below, each carrying its own recorded
    deviation comment: `FluxValeWeb.SiteAnalytics` renders the
    env-pinned Umami tag as a cross-origin
    `<script async>` — it must load from the analytics instance
    itself and render nothing at all when unconfigured, which a
    bundled app.js import can never do (#576). The second is
    `FluxValeWeb.Components.Turnstile` (#967): Cloudflare's widget
    must load from challenges.cloudflare.com, and it renders nothing
    at all when no site key is configured.

## Toolchain recipes (session-tested — read before scaffolding)

- **Generator + layout**: `mix ash.gen.resource
  FluxVale.<Domain>.Thing --domain FluxVale.<Domain> --yes …` writes
  `lib/flux_vale/<domain>.ex` + `lib/flux_vale/<domain>/…` — MOVE to
  the contexts layout
  (`contexts/<domain>.ex` + `contexts/<domain>/resources/thing.ex`);
  generators don't know it. Migrations: `mix ash.codegen <name>`
  (no `--yes` — the flag errors; codegen applies without prompting).
- **Credo survival** (`mix credo --strict` against
  `apps/platform/.credo.exs`, v1's port #32 — **stricter than
  stock**: `NestedFunctionCalls`, `PipeChainStart`, `SinglePipe`,
  `OnePipePerLine`, `BlockPipe`, `PipeIntoAnonymousFunctions`,
  `StrictModuleLayout` enabled; `test/support/` and a few web files
  (`flux_vale_web.ex`, `core_components.ex`, `telemetry.ex`) are
  excluded — the config is the source of truth. Run it on new files
  early, not first at `mix ci`):
  - pipelines start with a raw value — bind intermediates
    (`key_str = Atom.to_string(key)`)
  - never single-stage (`x |> f()` → `f(x)`)
  - operators aren't pipeable: `|> then(&(&1 < pct))` is sanctioned
  - a result-mapping helper deadlocks three checks (nested-call,
    single-pipe, pipe-chain-start): bind then call —
    `outcome = f(x)` … `verdict(outcome)`
  - deliberate type violations in tests (assert_raise on a
    wrong-typed literal) emit compile warnings under
    `--warnings-as-errors` — launder through `Enum.at(["str"], 0)`
    (types as `term()`); `apply/3` works but trips Refactor.Apply
- **Fresh worktree**: `mix deps.get`, then `MIX_ENV=test mix
  ash.setup` (and `mix ash.setup` for dev) — the test alias's
  `ash.setup --quiet` prefix has failed to apply brand-new migrations
  before; explicit env is the reliable path.
- **Misleading ash_postgres error**: a missing table surfaces as
  `Ash.Error.Changes.InvalidAttribute` ("Invalid value provided for
  key") — after adding a resource, check the migration ran before
  trusting the message.

## Project guidelines

- Use `mix precommit` alias when you are done with all changes and fix any pending issues
- Use the already included and available `:req` (`Req`) library for HTTP requests, **avoid** `:httpoison`, `:tesla`, and `:httpc`. Req is included by default and is the preferred HTTP client for Phoenix apps

### Phoenix v1.8 guidelines

- **Always** begin your LiveView templates with `<Layouts.app flash={@flash} ...>` which wraps all inner content
- The `MyAppWeb.Layouts` module is aliased in the `my_app_web.ex` file, so you can use it without needing to alias it again
- Anytime you run into errors with no `current_scope` assign:
  - You failed to follow the Authenticated Routes guidelines, or you failed to pass `current_scope` to `<Layouts.app>`
  - **Always** fix the `current_scope` error by moving your routes to the proper `live_session` and ensure you pass `current_scope` as needed
- Phoenix v1.8 moved the `<.flash_group>` component to the `Layouts` module. You are **forbidden** from calling `<.flash_group>` outside of the `layouts.ex` module
- Out of the box, `core_components.ex` imports an `<.icon name="hero-x-mark" class="w-5 h-5"/>` component for hero icons. **Always** use the `<.icon>` component for icons, **never** use `Heroicons` modules or similar
- **Always** use the imported `<.input>` component for form inputs from `core_components.ex` when available. `<.input>` is imported and using it will save steps and prevent errors
- If you override the default input classes (`<.input class="myclass px-2 py-1 rounded-lg">)`) class with your own values, no default classes are inherited, so your
custom classes must fully style the input

### JS and CSS guidelines

- **Use Tailwind CSS classes and custom CSS rules** to create polished, responsive, and visually stunning interfaces.
- Tailwindcss v4 **no longer needs a tailwind.config.js** and uses a new import syntax in `app.css`:

      @import "tailwindcss" source(none);
      @source "../css";
      @source "../js";
      @source "../../lib/my_app_web";

- **Always use and maintain this import syntax** in the app.css file for projects generated with `phx.new`
- **Never** use `@apply` when writing raw css
- **Always** manually write your own tailwind-based components instead of using daisyUI for a unique, world-class design
- Out of the box **only the app.js and app.css bundles are supported**
  - You cannot reference an external vendor'd script `src` or link `href` in the layouts
  - You must import the vendor deps into app.js and app.css to use them
  - **Never write inline <script>custom js</script> tags within templates**

### UI/UX & design guidelines

- **Produce world-class UI designs** with a focus on usability, aesthetics, and modern design principles
- Implement **subtle micro-interactions** (e.g., button hover effects, and smooth transitions)
- Ensure **clean typography, spacing, and layout balance** for a refined, premium look
- Focus on **delightful details** like hover effects, loading states, and smooth page transitions


<!-- usage-rules-start -->

<!-- phoenix:elixir-start -->
## Elixir guidelines

- Elixir lists **do not support index based access via the access syntax**

  **Never do this (invalid)**:

      i = 0
      mylist = ["blue", "green"]
      mylist[i]

  Instead, **always** use `Enum.at`, pattern matching, or `List` for index based list access, ie:

      i = 0
      mylist = ["blue", "green"]
      Enum.at(mylist, i)

- Elixir variables are immutable, but can be rebound, so for block expressions like `if`, `case`, `cond`, etc
  you *must* bind the result of the expression to a variable if you want to use it and you CANNOT rebind the result inside the expression, ie:

      # INVALID: we are rebinding inside the `if` and the result never gets assigned
      if connected?(socket) do
        socket = assign(socket, :val, val)
      end

      # VALID: we rebind the result of the `if` to a new variable
      socket =
        if connected?(socket) do
          assign(socket, :val, val)
        end

- **Never** nest multiple modules in the same file as it can cause cyclic dependencies and compilation errors
- **Never** use map access syntax (`changeset[:field]`) on structs as they do not implement the Access behaviour by default. For regular structs, you **must** access the fields directly, such as `my_struct.field` or use higher level APIs that are available on the struct if they exist, `Ecto.Changeset.get_field/2` for changesets
- Elixir's standard library has everything necessary for date and time manipulation. Familiarize yourself with the common `Time`, `Date`, `DateTime`, and `Calendar` interfaces by accessing their documentation as necessary. **Never** install additional dependencies unless asked or for date/time parsing (which you can use the `date_time_parser` package)
- Don't use `String.to_atom/1` on user input (memory leak risk)
- Predicate function names should not start with `is_` and should end in a question mark. Names like `is_thing` should be reserved for guards
- Elixir's builtin OTP primitives like `DynamicSupervisor` and `Registry`, require names in the child spec, such as `{DynamicSupervisor, name: MyApp.MyDynamicSup}`, then you can use `DynamicSupervisor.start_child(MyApp.MyDynamicSup, child_spec)`
- Use `Task.async_stream(collection, callback, options)` for concurrent enumeration with back-pressure. The majority of times you will want to pass `timeout: :infinity` as option

## Mix guidelines

- Read the docs and options before using tasks (by using `mix help task_name`)
- To debug test failures, run tests in a specific file with `mix test test/my_test.exs` or run all previously failed tests with `mix test --failed`
- `mix deps.clean --all` is **almost never needed**. **Avoid** using it unless you have good reason

## Test guidelines

- **A test module that calls a seed is `async: false`.** Seeds write shared rows (sizes, catalog apps, tags) with lookup-then-create, so a seeding test that runs beside any other test races that insert: a duplicate key, or 40P01 when both are in flight. ExUnit runs sync modules alone, which removes the overlap (#634, #667). A module that fabricates a row carrying a seeded unique value (an app slug the product keys on) is `async: false` too (#669); every other fixture value is unique to its test. A DB-side lock does not compose with the sandbox, because the rows outlive the lock's scope inside one test transaction.
- **Always use `start_supervised!/1`** to start processes in tests as it guarantees cleanup between tests
- **Avoid** `Process.sleep/1` and `Process.alive?/1` in tests
  - Instead of sleeping to wait for a process to finish, **always** use `Process.monitor/1` and assert on the DOWN message:

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

   - Instead of sleeping to synchronize before the next call, **always** use `_ = :sys.get_state/1` to ensure the process has handled prior messages
<!-- phoenix:elixir-end -->

<!-- phoenix:phoenix-start -->
## Phoenix guidelines

- Remember Phoenix router `scope` blocks include an optional alias which is prefixed for all routes within the scope. **Always** be mindful of this when creating routes within a scope to avoid duplicate module prefixes.

- You **never** need to create your own `alias` for route definitions! The `scope` provides the alias, ie:

      scope "/admin", AppWeb.Admin do
        pipe_through :browser

        live "/users", UserLive, :index
      end

  the UserLive route would point to the `AppWeb.Admin.UserLive` module

- `Phoenix.View` no longer is needed or included with Phoenix, don't use it
<!-- phoenix:phoenix-end -->


<!-- phoenix:html-start -->
## Phoenix HTML guidelines

- Phoenix templates **always** use `~H` or .html.heex files (known as HEEx), **never** use `~E`
- **Always** use the imported `Phoenix.Component.form/1` and `Phoenix.Component.inputs_for/1` function to build forms. **Never** use `Phoenix.HTML.form_for` or `Phoenix.HTML.inputs_for` as they are outdated
- When building forms **always** use the already imported `Phoenix.Component.to_form/2` (`assign(socket, form: to_form(...))` and `<.form for={@form} id="msg-form">`), then access those forms in the template via `@form[:field]`
- **Always** add unique DOM IDs to key elements (like forms, buttons, etc) when writing templates, these IDs can later be used in tests (`<.form for={@form} id="product-form">`)
- For "app wide" template imports, you can import/alias into the `my_app_web.ex`'s `html_helpers` block, so they will be available to all LiveViews, LiveComponent's, and all modules that do `use MyAppWeb, :html` (replace "my_app" by the actual app name)

- Elixir supports `if/else` but **does NOT support `if/else if` or `if/elsif`**. **Never use `else if` or `elseif` in Elixir**, **always** use `cond` or `case` for multiple conditionals.

  **Never do this (invalid)**:

      <%= if condition do %>
        ...
      <% else if other_condition %>
        ...
      <% end %>

  Instead **always** do this:

      <%= cond do %>
        <% condition -> %>
          ...
        <% condition2 -> %>
          ...
        <% true -> %>
          ...
      <% end %>

- HEEx require special tag annotation if you want to insert literal curly's like `{` or `}`. If you want to show a textual code snippet on the page in a `<pre>` or `<code>` block you *must* annotate the parent tag with `phx-no-curly-interpolation`:

      <code phx-no-curly-interpolation>
        let obj = {key: "val"}
      </code>

  Within `phx-no-curly-interpolation` annotated tags, you can use `{` and `}` without escaping them, and dynamic Elixir expressions can still be used with `<%= ... %>` syntax

- HEEx class attrs support lists, but you must **always** use list `[...]` syntax. You can use the class list syntax to conditionally add classes, **always do this for multiple class values**:

      <a class={[
        "px-2 text-white",
        @some_flag && "py-5",
        if(@other_condition, do: "border-red-500", else: "border-blue-100"),
        ...
      ]}>Text</a>

  and **always** wrap `if`'s inside `{...}` expressions with parens, like done above (`if(@other_condition, do: "...", else: "...")`)

  and **never** do this, since it's invalid (note the missing `[` and `]`):

      <a class={
        "px-2 text-white",
        @some_flag && "py-5"
      }> ...
      => Raises compile syntax error on invalid HEEx attr syntax

- **Never** use `<% Enum.each %>` or non-for comprehensions for generating template content, instead **always** use `<%= for item <- @collection do %>`
- HEEx HTML comments use `<%!-- comment --%>`. **Always** use the HEEx HTML comment syntax for template comments (`<%!-- comment --%>`)
- HEEx allows interpolation via `{...}` and `<%= ... %>`, but the `<%= %>` **only** works within tag bodies. **Always** use the `{...}` syntax for interpolation within tag attributes, and for interpolation of values within tag bodies. **Always** interpolate block constructs (if, cond, case, for) within tag bodies using `<%= ... %>`.

  **Always** do this:

      <div id={@id}>
        {@my_assign}
        <%= if @some_block_condition do %>
          {@another_assign}
        <% end %>
      </div>

  and **Never** do this – the program will terminate with a syntax error:

      <%!-- THIS IS INVALID NEVER EVER DO THIS --%>
      <div id="<%= @invalid_interpolation %>">
        {if @invalid_block_construct do}
        {end}
      </div>
<!-- phoenix:html-end -->

<!-- phoenix:liveview-start -->
## Phoenix LiveView guidelines

- **Never** use the deprecated `live_redirect` and `live_patch` functions, instead **always** use the `<.link navigate={href}>` and  `<.link patch={href}>` in templates, and `push_navigate` and `push_patch` functions LiveViews
- **Avoid LiveComponent's** unless you have a strong, specific need for them
- LiveViews should be named like `AppWeb.WeatherLive`, with a `Live` suffix. When you go to add LiveView routes to the router, the default `:browser` scope is **already aliased** with the `AppWeb` module, so you can just do `live "/weather", WeatherLive`

### LiveView streams

- **Always** use LiveView streams for collections for assigning regular lists to avoid memory ballooning and runtime termination with the following operations:
  - basic append of N items - `stream(socket, :messages, [new_msg])`
  - resetting stream with new items - `stream(socket, :messages, [new_msg], reset: true)` (e.g. for filtering items)
  - prepend to stream - `stream(socket, :messages, [new_msg], at: -1)`
  - deleting items - `stream_delete(socket, :messages, msg)`

- When using the `stream/3` interfaces in the LiveView, the LiveView template must 1) always set `phx-update="stream"` on the parent element, with a DOM id on the parent element like `id="messages"` and 2) consume the `@streams.stream_name` collection and use the id as the DOM id for each child. For a call like `stream(socket, :messages, [new_msg])` in the LiveView, the template would be:

      <div id="messages" phx-update="stream">
        <div :for={{id, msg} <- @streams.messages} id={id}>
          {msg.text}
        </div>
      </div>

- LiveView streams are *not* enumerable, so you cannot use `Enum.filter/2` or `Enum.reject/2` on them. Instead, if you want to filter, prune, or refresh a list of items on the UI, you **must refetch the data and re-stream the entire stream collection, passing reset: true**:

      def handle_event("filter", %{"filter" => filter}, socket) do
        # re-fetch the messages based on the filter
        messages = list_messages(filter)

        {:noreply,
         socket
         |> assign(:messages_empty?, messages == [])
         # reset the stream with the new messages
         |> stream(:messages, messages, reset: true)}
      end

- LiveView streams *do not support counting or empty states*. If you need to display a count, you must track it using a separate assign. For empty states, you can use Tailwind classes:

      <div id="tasks" phx-update="stream">
        <div class="hidden only:block">No tasks yet</div>
        <div :for={{id, task} <- @streams.tasks} id={id}>
          {task.name}
        </div>
      </div>

  The above only works if the empty state is the only HTML block alongside the stream for-comprehension.

- When updating an assign that should change content inside any streamed item(s), you MUST re-stream the items
  along with the updated assign:

      def handle_event("edit_message", %{"message_id" => message_id}, socket) do
        message = Chat.get_message!(message_id)
        edit_form = to_form(Chat.change_message(message, %{content: message.content}))

        # re-insert message so @editing_message_id toggle logic takes effect for that stream item
        {:noreply,
         socket
         |> stream_insert(:messages, message)
         |> assign(:editing_message_id, String.to_integer(message_id))
         |> assign(:edit_form, edit_form)}
      end

  And in the template:

      <div id="messages" phx-update="stream">
        <div :for={{id, message} <- @streams.messages} id={id} class="flex group">
          {message.username}
          <%= if @editing_message_id == message.id do %>
            <%!-- Edit mode --%>
            <.form for={@edit_form} id="edit-form-#{message.id}" phx-submit="save_edit">
              ...
            </.form>
          <% end %>
        </div>
      </div>

- **Never** use the deprecated `phx-update="append"` or `phx-update="prepend"` for collections

### LiveView JavaScript interop

- Remember anytime you use `phx-hook="MyHook"` and that JS hook manages its own DOM, you **must** also set the `phx-update="ignore"` attribute
- **Always** provide an unique DOM id alongside `phx-hook` otherwise a compiler error will be raised

LiveView hooks come in two flavors, 1) colocated js hooks for "inline" scripts defined inside HEEx,
and 2) external `phx-hook` annotations where JavaScript object literals are defined and passed to the `LiveSocket` constructor.

#### Inline colocated js hooks

**Never** write raw embedded `<script>` tags in heex as they are incompatible with LiveView.
Instead, **always use a colocated js hook script tag (`:type={Phoenix.LiveView.ColocatedHook}`)
when writing scripts inside the template**:

    <input type="text" name="user[phone_number]" id="user-phone-number" phx-hook=".PhoneNumber" />
    <script :type={Phoenix.LiveView.ColocatedHook} name=".PhoneNumber">
      export default {
        mounted() {
          this.el.addEventListener("input", e => {
            let match = this.el.value.replace(/\D/g, "").match(/^(\d{3})(\d{3})(\d{4})$/)
            if(match) {
              this.el.value = `${match[1]}-${match[2]}-${match[3]}`
            }
          })
        }
      }
    </script>

- colocated hooks are automatically integrated into the app.js bundle
- colocated hooks names **MUST ALWAYS** start with a `.` prefix, i.e. `.PhoneNumber`

#### External phx-hook

External JS hooks (`<div id="myhook" phx-hook="MyHook">`) must be placed in `assets/js/` and passed to the
LiveSocket constructor:

    const MyHook = {
      mounted() { ... }
    }
    let liveSocket = new LiveSocket("/live", Socket, {
      hooks: { MyHook }
    });

#### Pushing events between client and server

Use LiveView's `push_event/3` when you need to push events/data to the client for a phx-hook to handle.
**Always** return or rebind the socket on `push_event/3` when pushing events:

    # re-bind socket so we maintain event state to be pushed
    socket = push_event(socket, "my_event", %{...})

    # or return the modified socket directly:
    def handle_event("some_event", _, socket) do
      {:noreply, push_event(socket, "my_event", %{...})}
    end

Pushed events can then be picked up in a JS hook with `this.handleEvent`:

    mounted() {
      this.handleEvent("my_event", data => console.log("from server:", data));
    }

Clients can also push an event to the server and receive a reply with `this.pushEvent`:

    mounted() {
      this.el.addEventListener("click", e => {
        this.pushEvent("my_event", { one: 1 }, reply => console.log("got reply from server:", reply));
      })
    }

Where the server handled it via:

    def handle_event("my_event", %{"one" => 1}, socket) do
      {:reply, %{two: 2}, socket}
    end

### LiveView tests

- `Phoenix.LiveViewTest` module and `LazyHTML` (included) for making your assertions
- Form tests are driven by `Phoenix.LiveViewTest`'s `render_submit/2` and `render_change/2` functions
- Come up with a step-by-step test plan that splits major test cases into small, isolated files. You may start with simpler tests that verify content exists, gradually add interaction tests
- **Always reference the key element IDs you added in the LiveView templates in your tests** for `Phoenix.LiveViewTest` functions like `element/2`, `has_element/2`, selectors, etc
- **Never** tests again raw HTML, **always** use `element/2`, `has_element/2`, and similar: `assert has_element?(view, "#my-form")`
- Instead of relying on testing text content, which can change, favor testing for the presence of key elements
- Focus on testing outcomes rather than implementation details
- Be aware that `Phoenix.Component` functions like `<.form>` might produce different HTML than expected. Test against the output HTML structure, not your mental model of what you expect it to be
- When facing test failures with element selectors, add debug statements to print the actual HTML, but use `LazyHTML` selectors to limit the output, ie:

      html = render(view)
      document = LazyHTML.from_fragment(html)
      matches = LazyHTML.filter(document, "your-complex-selector")
      IO.inspect(matches, label: "Matches")
