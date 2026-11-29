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

  # Every msgid/msgid_plural line, any shape — the file header's
  # single empty msgid included. The strict @msgid_line must account
  # for all but that one, or an unmatched shape (a multi-line msgid,
  # an escaped quote) would bypass the gate in both files silently.
  @loose_msgid_line ~r/^msgid(?:_plural)? /m

  test "every locale's po msgid set equals its pot's, both directions" do
    locales = locale_dirs()
    domains = pot_domains()

    assert locales != [], "no locale dirs found under #{@gettext_dir}"
    assert domains != [], "no .pot files found under #{@gettext_dir}"

    for locale <- locales, domain <- domains do
      po = Path.join([@gettext_dir, locale, "LC_MESSAGES", "#{domain}.po"])
      pot = Path.join([@gettext_dir, "#{domain}.pot"])

      assert File.exists?(po), "#{po} is missing — every locale carries every domain"

      po_content = File.read!(po)
      pot_content = File.read!(pot)

      po_ids = active_msgids(po_content)
      pot_ids = active_msgids(pot_content)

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

      assert count_msgid_lines(po_content) ==
               count_strict_lines(po_content) + count_headers(po_content),
             "#{po} carries msgid lines the strict pattern does not account for — " <>
               "a multi-line msgid or an escaped quote bypasses the gate; widen @msgid_line"

      assert count_msgid_lines(pot_content) ==
               count_strict_lines(pot_content) + count_headers(pot_content),
             "#{pot} carries msgid lines the strict pattern does not account for — " <>
               "a multi-line msgid or an escaped quote bypasses the gate; widen @msgid_line"
    end

    for locale <- locales, po <- locale_po_files(locale) do
      domain = Path.basename(po, ".po")

      assert domain in domains,
             "#{po} has no #{domain}.pot — a po without its pot is never compared"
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

  defp count_msgid_lines(content) do
    matches = Regex.scan(@loose_msgid_line, content)
    length(matches)
  end

  defp count_strict_lines(content) do
    matches = Regex.scan(@msgid_line, content)
    length(matches)
  end

  # The one msgid line the strict pattern may miss is a header's
  # empty msgid: `msgid ""` whose next line is its msgstr. A
  # multi-line msgid opens with the same `msgid ""` but is followed
  # by a continuation, so the peek keeps it outside the budget —
  # the budget self-adjusts to however many genuine headers a file
  # carries (errors.pot has none today).
  defp count_headers(content) do
    lines = String.split(content, "\n")
    indexed = Enum.with_index(lines)

    Enum.count(indexed, fn {line, i} ->
      next = Enum.at(lines, i + 1, "")
      line == "msgid \"\"" and String.starts_with?(next, "msgstr")
    end)
  end

  defp locale_po_files(locale) do
    dir = Path.join([@gettext_dir, locale, "LC_MESSAGES"])
    glob = Path.join(dir, "*.po")
    Path.wildcard(glob)
  end
end
