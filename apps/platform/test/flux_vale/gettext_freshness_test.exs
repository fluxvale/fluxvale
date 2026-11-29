defmodule FluxVale.GettextFreshnessTest do
  @moduledoc """
  Translation freshness (#906): `mix ci` checks the POTs against the
  source (`gettext.extract --check-up-to-date`), but nothing compared
  the `.po` files to the POTs — a new msgid could pass CI with every
  locale missing the entry. This pins each locale's active msgid set
  to its domain's `.pot`, both directions — the `required_envs_test`
  posture (a repo file as a contract, asserted from both sides).

  The remedy when this reds: `MIX_ENV=test mix gettext.extract` (the
  POT side, already gated in the `ci` alias), then
  `mix gettext.merge priv/gettext`, and commit the result.
  """

  use ExUnit.Case, async: true

  @gettext_dir "priv/gettext"

  # One entry per active msgid/msgid_plural line: the header's empty
  # msgid never matches ([^"]+), and obsolete `#~ msgid` lines never
  # start a line, so both are naturally excluded.
  @msgid_line ~r/^msgid(?:_plural)? "([^"]+)"$/m

  test "every locale's po msgid set equals its pot's, both directions" do
    locales = locale_dirs()
    domains = pot_domains()

    assert locales != [], "no locale dirs found under #{@gettext_dir}"
    assert domains != [], "no .pot files found under #{@gettext_dir}"

    for locale <- locales, domain <- domains do
      po = Path.join([@gettext_dir, locale, "LC_MESSAGES", "#{domain}.po"])
      pot = Path.join([@gettext_dir, "#{domain}.pot"])

      assert File.exists?(po), "#{po} is missing — every locale carries every domain"

      po_ids = active_msgids(File.read!(po))
      pot_ids = active_msgids(File.read!(pot))

      missing = MapSet.difference(pot_ids, po_ids)
      extra = MapSet.difference(po_ids, pot_ids)

      assert MapSet.size(missing) == 0,
             "#{po} is missing: " <>
               Enum.join(missing, ", ") <>
               " — run MIX_ENV=test mix gettext.extract, then mix gettext.merge priv/gettext, and commit"

      assert MapSet.size(extra) == 0,
             "#{po} carries entries the pot no longer has: " <>
               Enum.join(extra, ", ") <>
               " — run mix gettext.merge priv/gettext and commit (merge drops removed entries)"
    end
  end

  defp pot_domains do
    glob = Path.join(@gettext_dir, "*.pot")
    pots = Path.wildcard(glob)
    Enum.map(pots, &Path.basename(&1, ".pot"))
  end

  defp locale_dirs do
    entries = File.ls!(@gettext_dir)

    Enum.filter(entries, fn entry ->
      dir = Path.join([@gettext_dir, entry, "LC_MESSAGES"])
      File.dir?(dir)
    end)
  end

  defp active_msgids(content) do
    ids = Regex.scan(@msgid_line, content, capture: :all_but_first)
    flat = List.flatten(ids)
    MapSet.new(flat)
  end
end
