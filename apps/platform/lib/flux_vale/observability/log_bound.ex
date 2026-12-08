defmodule FluxVale.Observability.LogBound do
  @moduledoc """
  Bounds what `:error` log bodies and crash reasons can carry, ahead
  of the PostHog handler forwarding them to PostHog Cloud EU
  ([ADR-0049](../../../../../docs/adr/00049-posthog-app-observability-split.md)).

  The contract is structure, never values: atoms, numbers, tuples and
  module names pass through; binaries collapse to a length stub
  (`"<binary:212>"`), charlists too (all-integer lists — Elixir prints
  them as text, `"<charlist:18>"`); map values collapse to their
  sorted key names. Exception structs become a plain map carrying the
  module and field names — bounding payloads is enough for the Ash/DB
  stacks to stay diagnostic.

  - `body_summary/1` — provider response bodies at `:error` sites
    (`keys=[data, meta]`, or type + size for a non-map body).
  - `bound/1` — mailer/Ash error reasons, kept structural for the
    site's `inspect/1`.
  """

  @spec body_summary(term()) :: String.t()
  def body_summary(body) when is_map(body) do
    keys =
      body
      |> Map.keys()
      |> Enum.map(&key_name/1)
      |> Enum.sort()

    "keys=[" <> Enum.join(keys, ", ") <> "]"
  end

  def body_summary(body) when is_binary(body), do: "string (#{byte_size(body)} bytes)"
  def body_summary(body) when is_list(body), do: "array (#{length(body)} items)"
  def body_summary(body), do: "#{type_name(body)} body"

  @spec bound(term()) :: term()
  def bound(term) when is_binary(term), do: "<binary:#{byte_size(term)}>"
  def bound(term) when is_atom(term), do: term
  def bound(term) when is_number(term), do: term

  def bound(charlist) when is_list(charlist) do
    # A charlist (a list whose elements are all integers) is TEXT in
    # Elixir's own printing — ~c"..." inspects as the string it is — so
    # it collapses to a length stub like a binary, never its codepoints.
    if charlist != [] and Enum.all?(charlist, &is_integer/1) do
      "<charlist:#{length(charlist)}>"
    else
      Enum.map(charlist, &bound/1)
    end
  end

  def bound(term) when is_tuple(term) do
    term
    |> Tuple.to_list()
    |> Enum.map(&bound/1)
    |> List.to_tuple()
  end

  # Exception structs become a PLAIN map carrying the module name and
  # bounded field values — never the struct itself. A struct's fields
  # can hold protocol-backed invariants (a MapSet's internal map, for
  # one), and replacing a field with a differently-shaped value makes
  # the struct's own inspect crash the log site this module protects.
  # The module name rides :module, NOT :__struct__ — a map whose
  # :__struct__ is an atom still dispatches to that struct module's
  # own Inspect implementation (struct patterns match on the
  # :__struct__ value alone), which is the exact fault this clause
  # exists to prevent. A plain map without :__struct__ inspects
  # unconditionally.
  def bound(term) when is_struct(term) do
    term
    |> Map.to_list()
    |> Map.new(fn
      {:__struct__, name} -> {:module, name}
      {key, value} -> {key, bound(value)}
    end)
  end

  def bound(term) when is_map(term) do
    term
    |> Map.keys()
    |> Enum.map(&bound_key_name/1)
    |> Enum.sort()
  end

  # pids, refs, functions — the inspect text carries no payload.
  def bound(term), do: inspect(term)

  # body_summary/1 is provider-schema-facing: JSON object keys are the
  # API's schema names and `keys=[customer_email]` IS the diagnostic,
  # so keys pass verbatim (a provider that ever keys PII is a new site
  # to fix). bound/1 is data-facing — a mailer reason can hold
  # anything — so its map clause stubs binary keys through
  # bound_key_name/1 instead.
  defp key_name(key) when is_atom(key), do: Atom.to_string(key)
  defp key_name(key) when is_binary(key), do: key
  defp key_name(key), do: inspect(key)

  defp bound_key_name(key) when is_atom(key), do: Atom.to_string(key)
  defp bound_key_name(key) when is_binary(key), do: "<binary:#{byte_size(key)}>"
  defp bound_key_name(key), do: inspect(key)

  defp type_name(nil), do: "null"
  defp type_name(term) when is_boolean(term), do: "boolean"
  defp type_name(term) when is_number(term), do: "number"
  defp type_name(term) when is_atom(term), do: "atom"
  defp type_name(_term), do: "term"
end
