defmodule FluxVale.Api.Scopes do
  @moduledoc """
  The `/api/v1` scope catalog and route table (#360).

  The top-level `FluxVale.Api` namespace is new and deliberate: this
  is the API *boundary* concern — which token may cross into which
  route — not a domain. Resource policies stay scope-unaware
  (ADR-0019 Am. 1); this module is the single place that knows the
  catalog, the implication rule, and the route table.

  Scopes are `<domain>:<access>` strings over six domains. `write`
  implies `read` for its domain; `wallet` and `catalog` are read-only
  for now (a `write` scope for them is not in the catalog —
  validation rejects it). There is no admin scope. `organizations`
  is the billing boundary's scope: a read-only token can inspect an
  org but never create, rename, or delete one.

  The route table maps `{method, path segments}` (under `/api/v1`,
  literals or `:_` wildcards) to the required scope, or `:any` for
  scopeless routes. It is written ONCE here, covering the whole S1
  route set (#360's plan); the coverage test asserts it both ways —
  every shipped route is mapped, and every pattern has a shipped
  route (a dead entry fails).
  """

  @read_domains [:instances, :backups, :gateways, :wallet, :catalog, :organizations]
  @write_domains [:instances, :backups, :gateways, :organizations]

  # The Ash request-context key carrying the calling PAT's scopes from
  # the boundary plug to /me's meta render (#484). ONE owner — the plug
  # writes it, the route reads it; drift here is a compile-time fix, not
  # a silent wrong answer (a bare atom in two modules degrades quietly
  # to "no scopes", indistinguishable from a session caller).
  @pat_scopes_context_key :pat_scopes
  @pat_resource_context_key :pat_resource

  @read_scopes Enum.map(@read_domains, &"#{&1}:read")
  @write_scopes Enum.map(@write_domains, &"#{&1}:write")

  @all_scopes @read_scopes ++ @write_scopes

  # #766: OAuth clients may ask for `offline_access` (the MCP guidance
  # for refresh tokens). Refresh is always issued here, so the scope is
  # accepted and advertised as a no-op, then stripped before anything
  # is stored or granted. It is deliberately NOT in @all_scopes: PAT
  # minting keeps its exact catalog.
  @oauth_pseudo_scopes ["offline_access"]
  @oauth_scopes @all_scopes ++ @oauth_pseudo_scopes

  # Product language for the catalog scopes, one description each.
  # Reused by both surfaces that show scope copy: the OAuth consent
  # page and developer-settings PAT minting.
  @scope_descriptions %{
    "catalog:read" => "Browse the app catalog and its versions",
    "instances:read" => "See your instances and their status",
    "instances:write" => "Deploy, start, stop, restart, resize, and destroy your instances",
    "backups:read" => "See backup settings and backup history",
    "backups:write" => "Configure backups, run them, and restore your instances",
    "gateways:read" => "See private-access gateways and custom domains",
    "gateways:write" => "Create and manage private-access gateways and custom domains",
    "wallet:read" => "See your wallet balance, runway, and ledger",
    "organizations:read" => "See your organizations",
    "organizations:write" => "Create, rename, and delete your organizations"
  }

  @read_domain_keys Enum.map(@read_domains, &Atom.to_string/1)
  @write_domain_keys Enum.map(@write_domains, &Atom.to_string/1)

  # The grouped catalog the scope picker renders (#892): one entry per
  # domain in read order, built at compile time from the lists above.
  # Map.fetch! on each description makes a future domain added without
  # a description entry fail compilation loudly.
  @domains Enum.map(@read_domains, fn domain ->
             key = Atom.to_string(domain)
             read_scope = "#{domain}:read"
             writable? = domain in @write_domains
             write_scope = if writable?, do: "#{domain}:write", else: nil

             write_description =
               if writable?, do: Map.fetch!(@scope_descriptions, write_scope), else: nil

             %{
               domain: domain,
               key: key,
               label: String.capitalize(key),
               read_scope: read_scope,
               write_scope: write_scope,
               writable?: writable?,
               read_description: Map.fetch!(@scope_descriptions, read_scope),
               write_description: write_description
             }
           end)

  # One entry per {method, pattern} — a pattern is the path segments
  # under /api/v1, each a literal string or the `:_` wildcard. When
  # several patterns match, the most literal one wins (see
  # required_scope/2), so `["instances", :_, "backup-setting"]` beats
  # `["instances", :_]`.
  @route_table [
    # /me and the OpenAPI document are scopeless — any live token.
    {{"GET", ["me"]}, :any},
    {{"GET", ["open_api"]}, :any},
    # #772: minting a scoped token is scopeless (any live token), and
    # the controller's own rule keeps the child within the caller's
    # scopes and lifetime — the privilege boundary is relative to the
    # caller, so no fixed route scope describes it.
    {{"POST", ["tokens"]}, :any},
    # The org is the billing boundary (#784): its reads ride the
    # domain's read scope, its writes the write scope — a read-only
    # token can inspect an org but never create, rename, or delete
    # one. Membership stays the policy underneath; the scope is the
    # boundary gate above it.
    {{"GET", ["organizations"]}, "organizations:read"},
    {{"POST", ["organizations"]}, "organizations:write"},
    # #784: the org resource's detail reads (refresh + import by slug).
    {{"GET", ["organizations", "by-slug", :_]}, "organizations:read"},
    {{"GET", ["organizations", :_]}, "organizations:read"},
    {{"PATCH", ["organizations", :_]}, "organizations:write"},
    {{"DELETE", ["organizations", :_]}, "organizations:write"},
    # Instances.
    {{"GET", ["instances"]}, "instances:read"},
    {{"POST", ["instances"]}, "instances:write"},
    # #770: the org-scoped collection the agent's onboarding read and
    # scoped list ride (member-fenced by the read policy).
    {{"GET", ["organizations", :_, "instances"]}, "instances:read"},
    # #731 T2: the slug lookup (slug is unique only per cluster; the
    # optional organization_id query arg narrows it).
    {{"GET", ["instances", "by-slug", :_]}, "instances:read"},
    {{"GET", ["instances", :_]}, "instances:read"},
    {{"PATCH", ["instances", :_, "deploy"]}, "instances:write"},
    {{"PATCH", ["instances", :_, "stop"]}, "instances:write"},
    {{"PATCH", ["instances", :_, "start"]}, "instances:write"},
    {{"PATCH", ["instances", :_, "always-on"]}, "instances:write"},
    {{"PATCH", ["instances", :_, "exposure"]}, "instances:write"},
    # #493: the stopped-first resize rides the same write scope.
    {{"PATCH", ["instances", :_, "resize"]}, "instances:write"},
    # #731 T1: the in-place env merge.
    {{"PATCH", ["instances", :_, "env"]}, "instances:write"},
    # #998: the member restart roll, the same write scope.
    {{"PATCH", ["instances", :_, "restart"]}, "instances:write"},
    # #250 (ADR-0046): the member storage-request verbs ride the
    # instances domain — approve/reject/retry stay web-only (no admin
    # scope exists).
    {{"POST", ["instances", :_, "storage-requests"]}, "instances:write"},
    {{"GET", ["instances", :_, "storage-requests"]}, "instances:read"},
    {{"GET", ["storage-requests", :_]}, "instances:read"},
    {{"DELETE", ["instances", :_]}, "instances:write"},
    # #597 S4: the PocketID wiring verb — an instance write.
    {{"POST", ["instances", :_, "connect-pocketid"]}, "instances:write"},
    # #731 T3: the wiring's other verbs — disconnect/rotate write, the
    # provider's state read is a plain instance read.
    {{"POST", ["instances", :_, "disconnect-pocketid"]}, "instances:write"},
    {{"POST", ["instances", :_, "rotate-pocketid-secret"]}, "instances:write"},
    {{"GET", ["instances", :_, "pocket-id-wiring"]}, "instances:read"},
    # S6 (#751): the member custom-address verbs — an instance write to
    # mint/remove, an instance read to list.
    {{"POST", ["instances", :_, "hostnames"]}, "instances:write"},
    {{"GET", ["instances", :_, "hostnames"]}, "instances:read"},
    {{"DELETE", ["instance-hostnames", :_]}, "instances:write"},
    # Backups.
    {{"GET", ["instances", :_, "backup-setting"]}, "backups:read"},
    {{"GET", ["instances", :_, "backup-runs"]}, "backups:read"},
    {{"POST", ["instances", :_, "backup-setting"]}, "backups:write"},
    {{"PATCH", ["backup-settings", :_]}, "backups:write"},
    {{"DELETE", ["backup-settings", :_]}, "backups:write"},
    {{"POST", ["instances", :_, "backup-runs"]}, "backups:write"},
    {{"POST", ["instances", :_, "backup-runs", :_, "restore"]}, "backups:write"},
    # Access gateways.
    {{"GET", ["organizations", :_, "access-gateway"]}, "gateways:read"},
    {{"POST", ["access-gateways"]}, "gateways:write"},
    {{"PATCH", ["access-gateways", :_, "resume"]}, "gateways:write"},
    {{"PATCH", ["access-gateways", :_, "api-token"]}, "gateways:write"},
    {{"POST", ["access-gateways", :_, "attachments"]}, "gateways:write"},
    {{"DELETE", ["access-gateways", :_, "attachments", :_]}, "gateways:write"},
    # Access domains (#482, ADR-0040): custom domains serve the
    # private-access edge, so they ride the gateways domain — no new
    # scope string for them.
    {{"POST", ["access-domains"]}, "gateways:write"},
    {{"GET", ["organizations", :_, "access-domains"]}, "gateways:read"},
    {{"GET", ["access-domains", :_]}, "gateways:read"},
    # The pre-registration delegation preview (#783) — a gateway-family
    # read; the path is distinct so /access-domains/:id cannot shadow it.
    {{"GET", ["domain-delegations", :_]}, "gateways:read"},
    {{"PATCH", ["access-domains", :_, "resume"]}, "gateways:write"},
    {{"DELETE", ["access-domains", :_]}, "gateways:write"},
    # Wallet (read-only in S1).
    {{"GET", ["organizations", :_, "wallet"]}, "wallet:read"},
    {{"GET", ["organizations", :_, "wallet", "runway"]}, "wallet:read"},
    {{"GET", ["wallets", :_, "ledger-entries"]}, "wallet:read"},
    # Catalog (read-only in S1).
    {{"GET", ["apps"]}, "catalog:read"},
    {{"GET", ["apps", :_]}, "catalog:read"},
    {{"GET", ["apps", :_, "versions"]}, "catalog:read"},
    {{"GET", ["app-versions", :_, "quote"]}, "catalog:read"},
    {{"GET", ["app-versions", :_]}, "catalog:read"},
    # Public pricing data (#770) — the quote is the /pricing
    # calculator's arithmetic; any live token may ask.
    {{"GET", ["pricing", "quote"]}, :any}
  ]

  @doc """
  Every grantable scope string in the S1 catalog.
  """
  @spec all_scopes() :: [String.t()]
  def all_scopes, do: @all_scopes

  @doc """
  Every scope an OAuth authorization request may name (#766): the
  catalog plus the `offline_access` no-op.
  """
  @spec oauth_scopes() :: [String.t()]
  def oauth_scopes, do: @oauth_scopes

  @doc """
  Product-language description for a catalog scope, shown on the OAuth
  consent page and in developer-settings PAT minting. An unknown scope
  falls back to its raw string (never a crash).
  """
  @spec describe(String.t()) :: String.t()
  def describe(scope), do: Map.get(@scope_descriptions, scope, scope)

  @doc """
  The grouped domain catalog for the scope picker (#892): one entry
  per domain in catalog order, each with its key, label, scopes, and
  descriptions. A read-only domain carries a nil write scope and nil
  write description.
  """
  @spec domains() :: [map()]
  def domains, do: @domains

  @doc """
  Every domain key at the `"none"` level: the picker's starting level
  map.
  """
  @spec default_levels() :: %{String.t() => String.t()}
  def default_levels, do: Map.new(@read_domain_keys, &{&1, "none"})

  @doc """
  Expands one domain's level to its catalog scopes. `"none"` expands
  to no scopes, `"read"` to the domain's read scope, and `"write"` to
  both scopes. `"write"` on a read-only domain is an error, as are an
  unknown domain, an unknown level, and non-binary input.
  """
  @spec scopes_for_level(String.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, {:invalid_scope, String.t()}}
  def scopes_for_level(domain, "none") when domain in @read_domain_keys, do: {:ok, []}

  def scopes_for_level(domain, "read") when domain in @read_domain_keys,
    do: {:ok, ["#{domain}:read"]}

  def scopes_for_level(domain, "write") when domain in @write_domain_keys,
    do: {:ok, ["#{domain}:read", "#{domain}:write"]}

  def scopes_for_level(domain, "write") when domain in @read_domain_keys,
    do: {:error, {:invalid_scope, "#{domain}:write"}}

  def scopes_for_level(domain, level) when is_binary(domain) and is_binary(level),
    do: {:error, {:invalid_scope, "#{domain}:#{level}"}}

  def scopes_for_level(domain, level),
    do: {:error, {:invalid_scope, "#{inspect(domain)}:#{inspect(level)}"}}

  @doc """
  Expands a `%{domain_key => level}` map to the flat scope list in
  catalog order. Absent domains default to `"none"`. Every entry is
  validated first, so an unknown domain key or an invalid level fails
  closed instead of being ignored. Anything that is not a plain map, a
  struct included, is an error.
  """
  @spec scopes_for_levels(map()) :: {:ok, [String.t()]} | {:error, {:invalid_scope, String.t()}}
  def scopes_for_levels(levels) when is_map(levels) and not is_struct(levels) do
    case validate_levels(levels) do
      :ok -> expand_levels(levels)
      {:error, _reason} = error -> error
    end
  end

  def scopes_for_levels(_other), do: {:error, {:invalid_scope, "invalid"}}

  @doc """
  Validates an OAuth scope list: every entry must be a catalog scope
  or `offline_access`, and no entry may repeat.
  """
  @spec validate_oauth([String.t()]) ::
          :ok | {:error, {:invalid_scope | :duplicate_scope, String.t()}}
  def validate_oauth(scopes) do
    cond do
      duplicate = find_duplicate(scopes) ->
        {:error, {:duplicate_scope, duplicate}}

      invalid = Enum.find(scopes, &(&1 not in @oauth_scopes)) ->
        {:error, {:invalid_scope, invalid}}

      true ->
        :ok
    end
  end

  @doc """
  Drops the `offline_access` no-op before a grant is stored or
  returned.
  """
  @spec strip_oauth([String.t()]) :: [String.t()]
  def strip_oauth(scopes), do: Enum.reject(scopes, &(&1 in @oauth_pseudo_scopes))

  @doc """
  The Ash request-context key the boundary plug writes the calling
  PAT's scopes under (#484) — `/me`'s meta render reads the same key.
  """
  @spec pat_scopes_context_key() :: atom()
  def pat_scopes_context_key, do: @pat_scopes_context_key

  @doc """
  The Ash request-context key carrying the calling token's RFC 8707
  resource (nil for a PAT) — `/me`'s meta render reads it so the MCP
  resource server can check the audience it was issued for.
  """
  @spec pat_resource_context_key() :: atom()
  def pat_resource_context_key, do: @pat_resource_context_key

  @doc """
  The route table itself — `{{method, pattern}, scope}` pairs — for
  the coverage test's reverse direction (a pattern no shipped route
  matches is a dead entry).
  """
  @spec route_table() :: [{{String.t(), [String.t() | :_]}, :any | String.t()}]
  def route_table, do: @route_table

  @doc """
  Is `scope` a catalog scope? (`wallet:write` and unknown domains are
  not — there is no grantable write scope for them in S1.)
  """
  @spec valid_scope?(String.t()) :: boolean()
  def valid_scope?(scope) when is_binary(scope), do: scope in @all_scopes
  def valid_scope?(_other), do: false

  @doc """
  Validates a scope list for minting: every entry must be in the
  catalog and appear at most once.

  Returns `:ok` or `{:error, {:invalid_scope, scope}}` /
  `{:error, {:duplicate_scope, scope}}`.
  """
  @spec validate([String.t()]) :: :ok | {:error, {:invalid_scope | :duplicate_scope, String.t()}}
  def validate(scopes) do
    cond do
      duplicate = find_duplicate(scopes) ->
        {:error, {:duplicate_scope, duplicate}}

      invalid = Enum.find(scopes, &(not valid_scope?(&1))) ->
        {:error, {:invalid_scope, invalid}}

      true ->
        :ok
    end
  end

  @doc """
  Does `granted` cover `required`? An exact match always does, and a
  domain's `write` grant covers its `read` scope (write implies
  read). `read` never implies `write`.
  """
  @spec grants?([String.t()], String.t()) :: boolean()
  def grants?(granted, required) do
    required in granted or write_counterpart(required) in granted
  end

  @doc """
  The required scope for `method` + `path_segments` (the segments
  under `/api/v1`).

  Returns `{:ok, scope}` (a scope string, or `:any` for scopeless
  routes) or `:error` when no pattern matches — the deny-by-default
  arm the boundary plug turns into a 403 for token callers.
  """
  @spec required_scope(String.t() | atom(), [String.t()]) :: {:ok, String.t() | :any} | :error
  def required_scope(method, segments) do
    # Callers arrive with both shapes — conn.method is an uppercase
    # string, ash_json_api route entities carry lowercase atoms.
    normalized = String.upcase("#{method}")

    matches =
      Enum.filter(@route_table, fn {{mapped_method, pattern}, _scope} ->
        mapped_method == normalized and matches?(pattern, segments)
      end)

    case most_specific(matches) do
      nil -> :error
      {_pattern, scope} -> {:ok, scope}
    end
  end

  # Length must match and every position must agree — a literal only
  # equals its string, the `:_` atom (the table's wildcard) matches
  # any one segment.
  defp matches?(pattern, segments) when length(pattern) == length(segments) do
    pattern
    |> Enum.zip(segments)
    |> Enum.all?(fn
      {:_, _segment} -> true
      {literal, segment} -> literal == segment
    end)
  end

  defp matches?(_pattern, _segments), do: false

  # Most literals wins — the longest/most-specific pattern. An empty
  # match list (the `fn -> nil` fallback) is the :error arm above.
  defp most_specific(matches) do
    Enum.max_by(
      matches,
      fn {{_method, pattern}, _scope} -> literal_count(pattern) end,
      fn -> nil end
    )
  end

  defp literal_count(pattern), do: Enum.count(pattern, &is_binary/1)

  defp find_duplicate(scopes) do
    Enum.find(scopes, fn scope -> Enum.count(scopes, &(&1 == scope)) > 1 end)
  end

  # "instances:read" -> "instances:write". For anything that isn't a
  # :read scope the counterpart equals the input, which the first
  # membership test already covered — the second test is then a
  # harmless repeat.
  defp write_counterpart(required), do: String.replace_suffix(required, ":read", ":write")

  # Every {domain, level} entry must expand cleanly before anything is
  # built: an unknown domain key or an invalid level fails closed here
  # rather than being skipped by the catalog-order walk below.
  defp validate_levels(levels) do
    Enum.reduce_while(levels, :ok, fn {domain, level}, acc ->
      outcome = scopes_for_level(domain, level)

      case outcome do
        {:ok, _scopes} -> {:cont, acc}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  # validate_levels/1 proved every entry expands, so the match below
  # cannot fail: a MatchError would mean the two passes drifted.
  defp expand_levels(levels) do
    scopes =
      Enum.flat_map(@read_domain_keys, fn key ->
        level = Map.get(levels, key, "none")
        {:ok, domain_scopes} = scopes_for_level(key, level)
        domain_scopes
      end)

    {:ok, scopes}
  end
end
