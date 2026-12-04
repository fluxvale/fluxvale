defmodule FluxVale.Ops.FeatureFlags do
  @moduledoc """
  The flag evaluator — the only sanctioned way to ask "is this on for this
  actor?" (ADR-0023 §2 + Am. 4). Never read `FeatureFlag` rows ad hoc.

  The call signature follows FunWithFlags (Am. 4: the interface adopted,
  the library not) — muscle memory carries over:

      FeatureFlags.enabled?(:forgejo_deploys)
      FeatureFlags.enabled?(:forgejo_deploys, for: user)
      FeatureFlags.enable(:forgejo_deploys, actor: admin)
      FeatureFlags.enable(:forgejo_deploys, percentage: 50, actor: admin)
      FeatureFlags.disable(:forgejo_deploys, actor: admin)

  Reads (`enabled?`) are the product-facing edge: declare-gated, row
  fetched uncached — correct and instantly consistent (~1 ms at beta
  scale; short-TTL ETS caching only if metrics ever demand it).
  `decide/3` is the decision core, pure given the row — kept public
  because the deferred curated flag view (ADR-0023 Am. 2) will want
  exactly this over rows it already holds.

  Decision semantics:

  - **missing row = disabled** — fail-closed: no row anywhere means the new
    thing is off everywhere (prod-safe before seeds).
  - **undeclared key raises** — data absence (no row) fails closed, but a
    typo'd key is a *code bug* and gets a loud `ArgumentError` instead of a
    silent `false` that can never turn on. Writes are declare-gated too:
    the verbs refuse to mint rows no read can ever reach.
  - **percentage rollouts are sticky** — `:erlang.phash2({key, user_id})`
    rem 100 < pct buckets each user deterministically; no flip-flopping
    between requests. Actors we cannot bucket — anonymous (nil) or an
    id-less map — fail closed on partial rollouts: treating all such
    traffic as one unit would make pct an all-or-nothing switch for
    visitors. Full-on flags (enabled, nil pct) apply to everyone,
    anonymous included — flags gate what visitors see too.

  Per-env values are free by construction: staging and prod have separate
  databases (ADR-0010).
  """

  alias FluxVale.Ops.FeatureFlag

  @typedoc "A FeatureFlag row as stored (any shape the resource can hold)."
  @type flag_row :: %FeatureFlag{}

  # The declared flag catalog — atom safety lives here (ADR-0023 §2): DB
  # string keys convert to atoms ONLY through this list, never through
  # String.to_atom/1 on DB input (the v1 catalog-seeds lesson).
  #
  # Mechanism-first (#25): the list shipped EMPTY until the first real
  # gated feature arrived.
  #
  # - `:pocketid_sso_wiring` (#597): the whole PocketID SSO surface —
  #   fail-closed (no row seeded): the custody card and (later slices)
  #   the wizard offer stay invisible until the flag is turned on.
  #   The instant-shutdown lever for upstream PocketID API drift
  #   (#597 §9); delete row + branch together once the flow is
  #   permanent.
  # - `:google_sign_in` (#642): the Google OIDC sign-in arm —
  #   fail-closed (no row seeded): the button and both controller
  #   hops stay off until the flag is on AND creds exist. The
  #   instant-shutdown lever; delete row + branch together once the
  #   flow is permanent.
  # - `:open_sign_up` (#982): JIT provisioning for non-team addresses
  #   on both sign-in doors (email code and Google) — the one
  #   predicate is FluxVale.Identity.Admission.provisioning_open?/1.
  #   Fail-closed (no row seeded): missing row = invitation-only,
  #   today's behavior exactly. The instant-shutdown lever (`disable`,
  #   no deploy, reads are uncached); delete row + branch together
  #   once open sign-up is permanent.
  @known_flags [:pocketid_sso_wiring, :google_sign_in, :open_sign_up]

  @doc """
  Is `key` enabled, anonymous evaluation? Same as `enabled?(key, for: nil)`.
  """
  @spec enabled?(atom()) :: boolean()
  def enabled?(key) when is_atom(key), do: enabled?(key, for: nil)

  @doc """
  Is `key` enabled for `actor`? `key` must be declared in `@known_flags`.
  """
  # Ash.Resource.Record.t() — the record type's own name; the shorter
  # Ash.Resource.record() alias is compiled out on OTP 29+ (ash's own
  # otp_release guard), so this spelling is the version-portable one.
  @spec enabled?(atom(), for: Ash.Resource.Record.t() | map() | nil) :: boolean()
  def enabled?(key, for: actor) when is_atom(key) do
    declared!(key)

    # authorize?: false — machine read of global config, same posture as
    # the seeds bootstrap. Flags aren't actor-scoped data; the read is not
    # an authorization question (mutations stay admin-gated, see the
    # resource's policies and the verbs below).
    key
    |> Atom.to_string()
    |> FeatureFlag.by_key!(authorize?: false, not_found_error?: false)
    |> decide(key, actor)
  end

  @doc """
  Enable `key`, authorized by `actor:` (a platform admin — the policy
  decides, not this module).

  Options:

  - `actor:` (required) — the acting admin record
  - `percentage:` (optional) — sets the rollout; omit to keep the row's
    existing `rollout_percentage` (nil on a fresh row = everyone)

  Creates the row if absent. Returns `:ok | {:error, reason}` (FunWithFlags
  convention, Am. 4).
  """
  @spec enable(atom(), keyword()) :: :ok | {:error, term()}
  def enable(key, opts) when is_atom(key) and is_list(opts) do
    declared!(key)

    actor = Keyword.fetch!(opts, :actor)
    # Explicit nil check, not ||: `0` is truthy so `||` handled it, but a
    # falsy bogus value (`percentage: false`) rode into "not given" and
    # silently preserved the old rollout instead of failing validation
    # (CodeRabbit, #36).
    given_pct = Keyword.get(opts, :percentage)
    key_str = Atom.to_string(key)

    outcome =
      case row(key_str) do
        nil ->
          FeatureFlag.create(key_str, %{enabled: true, rollout_percentage: given_pct},
            actor: actor
          )

        flag ->
          preserve = if is_nil(given_pct), do: flag.rollout_percentage, else: given_pct

          Ash.update(flag, %{enabled: true, rollout_percentage: preserve}, actor: actor)
      end

    verdict(outcome)
  end

  @doc """
  Disable `key`, authorized by `actor:` — keeps the row's
  `rollout_percentage` so a later `enable/2` resumes the same rollout.
  A no-op when no row exists (absence already means disabled — no row is
  materialized for a flag that never existed).

  Returns `:ok | {:error, reason}`.
  """
  @spec disable(atom(), keyword()) :: :ok | {:error, term()}
  def disable(key, opts) when is_atom(key) and is_list(opts) do
    declared!(key)

    # Data flow: key → string → row (nil or not) → switch off → verdict.
    # opts (not a fetched actor) flows into switch_off/2 so the actor is
    # only required when a row actually exists — same laziness as before.
    key
    |> Atom.to_string()
    |> row()
    |> switch_off(opts)
    |> verdict()
  end

  @doc """
  The decision core: what does `flag` (nil = missing row) mean for `actor`?

  Pure — no lookup, no policy, no clock. `key` is the declared atom used
  for sticky bucketing.
  """
  @spec decide(flag_row() | nil, atom(), Ash.Resource.Record.t() | map() | nil) :: boolean()
  def decide(nil, _key, _actor), do: false

  def decide(%FeatureFlag{enabled: false}, _key, _actor), do: false

  def decide(%FeatureFlag{enabled: true, rollout_percentage: nil}, _key, _actor), do: true

  def decide(%FeatureFlag{enabled: true, rollout_percentage: _pct}, _key, nil), do: false

  def decide(%FeatureFlag{enabled: true, rollout_percentage: pct}, key, %{id: id}) do
    # Sticky bucketing per ADR-0023 §2: term → hash → bucket → verdict.
    # NB: phash2 guarantees stability within an OTP release, not across
    # them — a deliberate major-bump (exact-pinned toolchain) may rebucket
    # users once. Revisit trigger: a rebucketed rollout ever causing real
    # confusion.
    {key, id}
    |> :erlang.phash2()
    |> rem(100)
    |> then(&(&1 < pct))
  end

  # Unbucketable actor — a map with no :id (the spec admits any map):
  # fail closed, same posture as the nil actor above.
  def decide(%FeatureFlag{enabled: true, rollout_percentage: _pct}, _key, _id_less), do: false

  # Enum.member? over `in`: the empty-list arm retired with the first
  # real flag (#597 S2), but the member? shape stays — it reads as
  # catalog membership, which is exactly the question.
  defp declared!(key) do
    if not Enum.member?(@known_flags, key) do
      raise ArgumentError,
            "undeclared feature flag #{inspect(key)} — declare it in " <>
              "FluxVale.Ops.FeatureFlags's @known_flags before gating on it"
    end
  end

  defp row(key_str) do
    FeatureFlag.by_key!(key_str, authorize?: false, not_found_error?: false)
  end

  # No row → already disabled by absence; nothing to materialize (Am. 4)
  defp switch_off(nil, _opts), do: {:ok, nil}

  defp switch_off(flag, opts),
    do: Ash.update(flag, %{enabled: false}, actor: Keyword.fetch!(opts, :actor))

  # {:ok, _} | {:error, reason} → the verbs' :ok | {:error, reason} contract
  defp verdict({:ok, _flag}), do: :ok
  defp verdict({:error, reason}), do: {:error, reason}

  @doc false
  # The declare gate as an accessor: seed writers assert membership so a
  # typo'd key can never create a permanently inert flag row.
  @spec known_flags :: [atom()]
  def known_flags, do: @known_flags
end
