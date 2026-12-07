defmodule FluxVale.Compare.Lint do
  @moduledoc """
  The comparison-page content lint (ADR-0044 Am. 3). Three jobs, all
  one-message-per-failure and prefixed with the file they came from:

  - **Frontmatter**: the eight comparison fields, present and
    well-formed — the title shape (`FluxVale vs <right> - <descriptor>
    - FluxVale`), the slug equal to the filename stem and to the
    competitor's slugified name, the left side pinned to FluxVale, a
    past `verified` date, the alternatives wording in the description,
    sourced links, the feature table's group/row/column grammar, and
    exactly two internal further-reading entries. Unknown fields
    rejected — the blog and docs rule.
  - **Body**: the required H2 sections in order, the optional H2s only
    between "Which one fits" and the FAQ heading, `###` only under the
    FAQ, 3 to 6 FAQ questions in the docs FAQ grammar (via
    `FluxVale.Docs.Faq`, so the text reducer and the lint cannot
    disagree), no markdown table in the body (the feature table is
    frontmatter data), the first question worded for the alternatives
    intent, and the one-competitor rejections (#1024): an H2 ending in
    "alternatives" fails and every unexpected H2 fails, both read on
    the parsed document's headings through one normalized text (no
    fence spelling hides either), every heading the page renders is a
    plain ATX `## ` section or a `### ` question (setext, wrong-level
    and quoted spellings fail), and every outbound link and `sources`
    url must sit on FluxVale's domain or the competitor's, subdomains
    included.
  - **Copy**: no em dashes and no semicolons in page copy — every
    frontmatter string, and body prose (code spans excluded — the rule
    is grep-able on the words a reader sees).

  `mix compare.lint` (in `mix ci`) is the caller against the SOURCE
  tree; `FluxVale.Compare.Loader.load!/1` re-checks the synced priv
  copy at boot so invalid content cannot deploy either.
  """

  alias FluxVale.Accounts
  alias FluxVale.Docs.Faq
  alias FluxVale.Markdown
  alias FluxVale.Pricing

  @known_fields ~w(title description slug pair verified sources feature_table further_reading)
  @required_fields @known_fields
  @string_fields ~w(title description slug)

  @left_name "FluxVale"
  @left_url "https://fluxvale.com"
  @fluxvale_column "fluxvale"
  @faq_heading "Frequently asked questions"

  # The slug is a URL path segment and a markdown link target: the
  # blog lane's slug format is the one path-safe shape, so a slug
  # carrying a delimiter (#, ?, |) fails here instead of breaking the
  # route, the .md link, or the llms.txt line that points at it.
  @slug_format ~r/^[a-z0-9]+(?:-[a-z0-9]+)*$/

  @descriptor_min 20
  @descriptor_max 60
  @description_max 155
  @cell_max 60
  @groups_min 2
  @groups_max 6
  @rows_min 3
  @rows_max 12
  @faq_min 3
  @faq_max 6

  @em_dash "\u2014"

  @doc """
  Lints a comparison content root: every `*.md` file against the
  frontmatter, body, and copy rules. `:ok` or every failure, one
  message each, prefixed with the file it came from.
  """
  @spec check(Path.t()) :: :ok | {:error, [String.t()]}
  def check(dir) do
    # A mistyped directory argument must not read as "no content, all
    # fine": file_paths/1 returns [] for a missing root, so existence
    # is checked first. An existing empty directory keeps its
    # "no pages" semantics.
    if File.dir?(dir) do
      errors =
        dir
        |> file_paths()
        |> Enum.flat_map(&file_errors(&1, dir))

      if errors == [], do: :ok, else: {:error, errors}
    else
      {:error, ["compare content root #{inspect(dir)} does not exist"]}
    end
  end

  @doc """
  The `*.md` files of a content directory, sorted — one stable page
  order for lint, compile, and the reload stamp.
  """
  @spec file_paths(Path.t()) :: [Path.t()]
  def file_paths(dir) do
    dir
    |> Path.join("*.md")
    |> Path.wildcard()
    |> Enum.sort()
  end

  @doc """
  Splits one comparison body at the `## Frequently asked questions`
  heading: the prose before it (the loader's `body_html` source) and
  the questions after it (the FAQ slice both this lint and the loader
  parse through `FluxVale.Docs.Faq`). The heading itself belongs to
  neither half — the page template renders the FAQ section itself.
  The FAQ half is `nil` when the heading is absent; the H2 rules
  report that, and the loader never sees it (`load!/1` lints first).
  """
  @spec faq_split(String.t()) :: {String.t(), String.t() | nil}
  def faq_split(body) do
    lines = String.split(body, "\n")

    case faq_heading_index(lines) do
      nil ->
        {body, nil}

      index ->
        {prose_lines, faq_lines} = Enum.split(lines, index)
        prose = Enum.join(prose_lines, "\n")

        faq =
          faq_lines
          |> Enum.drop(1)
          |> Enum.join("\n")

        {prose, faq}
    end
  end

  @doc """
  Splits one comparison file into its frontmatter map (string keys,
  raw YAML values) and the markdown body. `{:error, reason}` for a
  missing or malformed frontmatter block or invalid YAML. The shared
  `FluxVale.Markdown` split — one grammar across the three lanes.
  """
  @spec parse(Path.t()) ::
          {:ok, %{required(String.t()) => term()}, String.t()} | {:error, String.t()}
  def parse(path), do: Markdown.parse_file(path)

  # ---- Per file ----

  defp file_errors(path, _dir) do
    prefix = Path.basename(path)
    stem = Path.basename(path, ".md")

    case parse(path) do
      {:error, reason} ->
        ["#{prefix}: #{reason}"]

      {:ok, attrs, body} ->
        errors = file_errors(prefix, stem, attrs, body)
        Enum.map(errors, &"#{prefix}: #{&1}")
    end
  end

  defp file_errors(_prefix, stem, attrs, body) do
    required_field_errors(attrs) ++
      string_field_errors(attrs) ++
      unknown_field_errors(attrs) ++
      title_errors(attrs) ++
      slug_errors(attrs, stem) ++
      pair_errors(attrs) ++
      verified_errors(attrs) ++
      description_errors(attrs) ++
      sources_errors(attrs) ++
      feature_table_errors(attrs) ++
      further_reading_errors(attrs) ++
      frontmatter_copy_errors(attrs) ++
      body_errors(attrs, body)
  end

  # ---- Frontmatter fields ----

  # The right side's name, when the pair is well-formed enough to name
  # one — the title, slug, and H2 rules ride it, and stay quiet (their
  # own pair errors report) when it is not.
  defp right_name(attrs) do
    case attrs["pair"] do
      %{"right" => %{"name" => name}} when is_binary(name) and name != "" ->
        name

      _other ->
        nil
    end
  end

  defp right_slug(attrs) do
    case right_name(attrs) do
      nil -> nil
      name -> slugify(name)
    end
  end

  defp required_field_errors(attrs) do
    for field <- @required_fields,
        blank?(attrs[field]) do
      "missing required field \"#{field}\""
    end
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: false

  defp string_field_errors(attrs) do
    for field <- @string_fields,
        Map.has_key?(attrs, field),
        not is_binary(attrs[field]) do
      "\"#{field}\" must be a string"
    end
  end

  defp unknown_field_errors(attrs) do
    unknown = for key <- Map.keys(attrs), key not in @known_fields, do: key

    if unknown == [] do
      []
    else
      names =
        unknown
        |> Enum.sort()
        |> Enum.join(", ")

      allowed = Enum.join(@known_fields, ", ")
      ["unknown field(s) #{names} — allowed: #{allowed}"]
    end
  end

  # The title shape: "FluxVale vs <right name> - <descriptor> -
  # FluxVale", plain hyphens as the separators, so the middle splits
  # on " - " into exactly the right name and the descriptor. "vs."
  # with a period fails the prefix match by construction.
  defp title_errors(attrs) do
    case attrs["title"] do
      title when is_binary(title) ->
        title_shape_errors(title, right_name(attrs))

      _other ->
        []
    end
  end

  defp title_shape_errors(title, right_name) do
    prefix = "FluxVale vs "
    suffix = " - FluxVale"

    cond do
      not String.starts_with?(title, prefix) ->
        ["title must open with \"#{prefix}<right name>\" (vs with no period)"]

      not String.ends_with?(title, suffix) ->
        ["title must end with \"#{suffix}\""]

      true ->
        middle = middle_slice(title, prefix, suffix)
        title_middle_errors(middle, right_name)
    end
  end

  defp middle_slice(title, prefix, suffix) do
    # Overlapping prefix and suffix bounds (a title like
    # "FluxVale vs - FluxVale") pass the boundary checks above but
    # would hand String.slice/3 a negative length and raise. The
    # negative case reads as an empty middle, which the shape rule
    # below reports instead of a crash.
    length = String.length(title) - String.length(prefix) - String.length(suffix)

    if length >= 0 do
      String.slice(title, String.length(prefix), length)
    else
      ""
    end
  end

  defp title_middle_errors(middle, right_name) do
    case String.split(middle, " - ") do
      [named, descriptor] ->
        named_errors(named, right_name) ++ descriptor_errors(descriptor)

      _other ->
        [
          "title must be \"FluxVale vs <right name> - <descriptor> - FluxVale\" with plain hyphens"
        ]
    end
  end

  defp named_errors(named, right_name) when is_binary(right_name) do
    if named == right_name do
      []
    else
      ["title must name the right side \"#{right_name}\" exactly (#{named})"]
    end
  end

  defp named_errors(_named, _right_name), do: []

  defp descriptor_errors(descriptor) do
    length = String.length(descriptor)

    if length in @descriptor_min..@descriptor_max do
      []
    else
      ["title descriptor must be #{@descriptor_min} to #{@descriptor_max} characters (#{length})"]
    end
  end

  defp slug_errors(attrs, stem) do
    case attrs["slug"] do
      slug when is_binary(slug) ->
        stem_errors(slug, stem) ++
          format_errors(slug) ++
          derived_errors(slug, right_name(attrs))

      _other ->
        []
    end
  end

  defp format_errors(slug) do
    if slug =~ @slug_format do
      []
    else
      ["\"slug\" (#{slug}) must be lowercase letters, digits and hyphens"]
    end
  end

  defp stem_errors(slug, stem) do
    if slug == stem do
      []
    else
      ["\"slug\" (#{slug}) must equal the filename stem (#{stem})"]
    end
  end

  defp derived_errors(slug, right_name) when is_binary(right_name) do
    derived = slugify(right_name)

    if slug == derived do
      []
    else
      ["\"slug\" (#{slug}) must equal the pair.right name slugified (#{derived})"]
    end
  end

  defp derived_errors(_slug, _right_name), do: []

  defp slugify(name) do
    name
    |> String.downcase()
    |> String.replace(" ", "-")
  end

  # pair.left is pinned — FluxVale's own name and origin URL, the
  # comparison grammar's fixed left side.
  defp pair_errors(attrs) do
    case attrs["pair"] do
      pair when is_map(pair) ->
        left_errors(pair["left"]) ++ right_errors(pair["right"])

      _other ->
        ["\"pair\" must be a mapping with left and right sides"]
    end
  end

  defp left_errors(%{"name" => @left_name, "url" => @left_url}), do: []

  defp left_errors(_left) do
    ["pair.left must be exactly name #{@left_name} and url #{@left_url}"]
  end

  defp right_errors(%{"name" => name, "url" => url}) do
    non_empty_errors(name, "pair.right.name") ++ url_errors(url, "pair.right.url")
  end

  defp right_errors(_right) do
    ["pair.right must carry a name and an http(s) url"]
  end

  defp non_empty_errors(name, label) when is_binary(name) do
    if String.trim(name) == "" do
      ["#{label} must be a non-empty string"]
    else
      []
    end
  end

  defp non_empty_errors(_name, label), do: ["#{label} must be a non-empty string"]

  defp url_errors(url, label) when is_binary(url) do
    uri = URI.parse(url)

    if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" do
      []
    else
      ["#{label} must be an http(s) url (#{url})"]
    end
  end

  defp url_errors(url, label), do: ["#{label} must be an http(s) url (#{inspect(url)})"]

  defp verified_errors(attrs) do
    case attrs["verified"] do
      # A missing verified is already the required-field rule's error,
      # so the nil arm stays quiet — the blog lint's date rule.
      nil ->
        []

      value when is_binary(value) ->
        case Date.from_iso8601(value) do
          {:ok, date} -> future_errors(date)
          {:error, _reason} -> ["\"verified\" must be a YYYY-MM-DD date (#{value})"]
        end

      _other ->
        ["\"verified\" must be a YYYY-MM-DD date"]
    end
  end

  defp future_errors(date) do
    if Date.compare(date, Date.utc_today()) == :gt do
      ["\"verified\" must not be in the future (#{Date.to_iso8601(date)})"]
    else
      []
    end
  end

  # The alternatives wording lives in the description — the title
  # carries the pair, the search intent rides here.
  defp description_errors(attrs) do
    case attrs["description"] do
      description when is_binary(description) ->
        length_errors(description) ++ intent_errors(description)

      _other ->
        []
    end
  end

  defp length_errors(description) do
    length = String.length(description)

    if length > @description_max do
      ["description must be #{@description_max} characters or fewer (#{length})"]
    else
      []
    end
  end

  defp intent_errors(description) do
    if description =~ "alternatives" do
      []
    else
      ["description must carry the alternatives wording (contain \"alternatives\")"]
    end
  end

  defp sources_errors(attrs) do
    case attrs["sources"] do
      sources when is_list(sources) ->
        empty_sources_errors(sources) ++
          Enum.flat_map(sources, &source_errors/1) ++
          source_domain_errors(sources, attrs)

      _other ->
        ["\"sources\" must be a non-empty list of label and url entries"]
    end
  end

  defp empty_sources_errors([]), do: ["\"sources\" must be a non-empty list"]
  defp empty_sources_errors(_sources), do: []

  defp source_errors(%{"label" => label, "url" => url}) do
    non_empty_errors(label, "source label") ++ url_errors(url, "source url")
  end

  defp source_errors(_source), do: ["each source must carry a label and an http(s) url"]

  defp feature_table_errors(attrs) do
    case attrs["feature_table"] do
      %{"groups" => groups} when is_list(groups) ->
        count_errors(length(groups), @groups_min, @groups_max, "feature_table groups") ++
          Enum.flat_map(groups, &group_errors(&1, right_slug(attrs)))

      _other ->
        ["feature_table must carry a groups list"]
    end
  end

  defp group_errors(%{"name" => name, "rows" => rows}, right_slug) when is_list(rows) do
    non_empty_errors(name, "feature_table group name") ++
      rows_errors(rows, right_slug)
  end

  defp group_errors(_group, _right_slug) do
    ["each feature_table group must carry a name and a rows list"]
  end

  defp rows_errors(rows, right_slug) do
    count_errors(length(rows), @rows_min, @rows_max, "feature_table group rows") ++
      Enum.flat_map(rows, &row_errors(&1, right_slug))
  end

  defp row_errors(%{"feature" => feature} = row, right_slug) do
    non_empty_errors(feature, "feature_table row feature") ++
      cell_errors(row, right_slug) ++
      fluxvale_amount_errors(row)
  end

  defp row_errors(_row, _right_slug) do
    ["each feature_table row must carry a feature"]
  end

  # The only FluxVale-side dollar figure a table may carry is the
  # welcome credit, and it must match the account setting exactly: the
  # amount is typed in the frontmatter so the HTML and .md renderers
  # treat it as any short string cell, and this check pins it to the
  # seam so a drifted amount fails the lint instead of the page.
  defp fluxvale_amount_errors(row) do
    cell = row[@fluxvale_column]

    if is_binary(cell) and String.contains?(cell, "$") and cell != welcome_credit() do
      [
        "the \"fluxvale\" cell #{inspect(cell)} carries a dollar figure: only the welcome credit (#{welcome_credit()}) may appear"
      ]
    else
      []
    end
  end

  defp welcome_credit do
    # The repo's one formatting seam (the pricing surfaces' own), with
    # the whole-dollar suffix trimmed to match the table's short
    # cells: a grant of 300 cents renders "$3" the way the competitor
    # column renders "$5", and a fractional grant keeps its cents.
    cents = Accounts.welcome_grant_cents()
    formatted = Pricing.format_usd(cents)
    String.replace_suffix(formatted, ".00", "")
  end

  # The column keys are exactly fluxvale and the competitor's slug,
  # nothing else — every row carries both cells and no third column.
  defp cell_errors(row, right_slug) when is_binary(right_slug) do
    columns = [@fluxvale_column, right_slug]
    present = Map.keys(row) -- ["feature"]

    for column <- columns, not Map.has_key?(row, column) do
      "feature_table row is missing a cell under \"#{column}\""
    end ++
      for key <- present, key not in columns do
        "unexpected feature_table column \"#{key}\" — columns are #{@fluxvale_column} and #{right_slug}"
      end ++
      cell_type_errors(row, columns)
  end

  defp cell_errors(_row, _right_slug), do: []

  defp cell_type_errors(row, columns) do
    for column <- columns,
        Map.has_key?(row, column),
        not cell_valid?(row[column]) do
      "the \"#{column}\" cell must be a boolean or a string of at most #{@cell_max} characters"
    end
  end

  defp cell_valid?(value) when is_boolean(value), do: true
  defp cell_valid?(value) when is_binary(value), do: String.length(value) <= @cell_max
  defp cell_valid?(_value), do: false

  defp further_reading_errors(attrs) do
    case attrs["further_reading"] do
      entries when is_list(entries) ->
        reading_count_errors(entries) ++ Enum.flat_map(entries, &reading_errors/1)

      _other ->
        ["further_reading must carry exactly two entries"]
    end
  end

  defp reading_count_errors(entries) when length(entries) == 2, do: []

  defp reading_count_errors(entries) do
    ["further_reading must carry exactly two entries (#{length(entries)})"]
  end

  defp reading_errors(%{"title" => title, "description" => description, "href" => href}) do
    non_empty_errors(title, "further_reading title") ++
      non_empty_errors(description, "further_reading description") ++
      href_errors(href)
  end

  defp reading_errors(_entry) do
    ["each further_reading entry must carry a title, a description and an internal href"]
  end

  defp href_errors(href) when is_binary(href) do
    cond do
      not String.starts_with?(href, "/") ->
        ["further_reading href must be an internal path starting with / (#{href})"]

      String.starts_with?(href, "//") ->
        ["further_reading href must be an internal path, not a network-path reference (#{href})"]

      String.contains?(href, "://") ->
        ["further_reading href must be internal, not a url (#{href})"]

      true ->
        []
    end
  end

  defp href_errors(href) do
    ["further_reading href must be an internal path (#{inspect(href)})"]
  end

  # ---- Copy: em dashes and semicolons, frontmatter strings ----

  defp frontmatter_copy_errors(attrs) do
    Enum.flat_map(attrs, fn {key, value} -> value_copy_errors(key, value) end)
  end

  defp value_copy_errors(key, value) when is_binary(value), do: banned_copy_errors(value, key)

  defp value_copy_errors(key, value) when is_map(value) do
    Enum.flat_map(value, fn {nested_key, nested} ->
      value_copy_errors("#{key}.#{nested_key}", nested)
    end)
  end

  defp value_copy_errors(key, value) when is_list(value) do
    indexed = Enum.with_index(value)

    Enum.flat_map(indexed, fn {nested, index} ->
      value_copy_errors("#{key}[#{index}]", nested)
    end)
  end

  defp value_copy_errors(_key, _value), do: []

  defp banned_copy_errors(text, where) do
    em_dash_errors =
      if String.contains?(text, @em_dash) do
        ["#{where}: em dashes are not allowed in page copy"]
      else
        []
      end

    semicolon_errors =
      if String.contains?(text, ";") do
        ["#{where}: semicolons are not allowed in page copy"]
      else
        []
      end

    em_dash_errors ++ semicolon_errors
  end

  # ---- Body ----

  defp body_errors(attrs, body) do
    {_prose, faq_markdown} = faq_split(body)
    h2s = h2_headings(body)
    document = Markdown.document(body)
    headings = heading_nodes(document.nodes)
    right_name = right_name(attrs)

    membership_errors(headings, right_name) ++
      h2_errors(h2s, right_name) ++
      heading_guard_errors(headings, body) ++
      h3_errors(body) ++
      faq_errors(faq_markdown, right_name) ++
      table_errors(body) ++
      body_copy_errors(body) ++
      link_domain_errors(attrs, body)
  end

  defp required_h2s(right_name) do
    [
      "Where they overlap",
      "Where FluxVale differs",
      "Where #{right_name} goes further",
      "Which one fits",
      @faq_heading
    ]
  end

  defp optional_h2s(right_name) do
    ["Moving from #{right_name}", "Running your apps on FluxVale"]
  end

  defp h2_errors(h2s, right_name) do
    required = required_h2s(right_name)

    required_h2_errors(h2s, required) ++
      optional_h2_errors(h2s, right_name)
  end

  # A trailing invisible character — a variation selector, a braille
  # blank, a Unicode format character — must not hide an alternatives
  # heading from the ends-with check (#1029): the reader still sees
  # the heading's words, so the check reads the normalized text.
  defp alternatives_heading?(text) do
    normalized = normalized_heading_text(text)
    String.ends_with?(normalized, "alternatives")
  end

  # A heading's normalized text is its letters, digits and spaces,
  # every other codepoint dropped, space runs collapsed to one space,
  # trimmed at both ends. Both heading checks — the alternatives
  # ends-with and the allowed-section membership — judge this text, so
  # a heading is judged once, by what a reader sees.
  defp normalized_heading_text(text) do
    kept = String.replace(text, ~r/[^\p{L}\p{Nd} ]+/u, "")
    collapsed = String.replace(kept, ~r/ +/, " ")
    String.trim(collapsed)
  end

  # The allowed-section list rides the parsed headings (#1032): a
  # level-2 heading a fence-parity desync hides from the raw line scan
  # still renders, and fails here on its normalized text. Headings
  # ending in "alternatives" ride the mirror
  # (alternatives_mirror_errors) — skipped so one heading is one error.
  defp membership_errors(headings, right_name) do
    required = required_h2s(right_name)
    allowed = required ++ optional_h2s(right_name)
    normalized_allowed = Enum.map(allowed, &normalized_heading_text/1)

    for {_line, 2, text} <- headings,
        normalized = normalized_heading_text(text),
        normalized not in normalized_allowed,
        not alternatives_heading?(normalized) do
      "unexpected H2 heading \"#{text}\""
    end
  end

  defp required_h2_errors(h2s, required) do
    found = Enum.map(required, fn text -> indexes_of(h2s, text) end)
    pairs = Enum.zip(required, found)

    heading_count_errors =
      Enum.flat_map(pairs, fn
        {_text, [_one]} -> []
        {text, []} -> ["missing required H2 heading \"#{text}\""]
        {text, _many} -> ["H2 heading \"#{text}\" appears more than once"]
      end)

    singles = for {_text, [one]} <- pairs, do: one

    order_errors =
      if Enum.sort(singles) == singles, do: [], else: ["required H2 headings are out of order"]

    heading_count_errors ++ order_errors
  end

  defp optional_h2_errors(h2s, right_name) do
    fit = indexes_of_normalized(h2s, "Which one fits")
    faq = indexes_of_normalized(h2s, @faq_heading)

    anchor_errors =
      anchor_duplication_errors(fit, "Which one fits") ++
        anchor_duplication_errors(faq, @faq_heading)

    optionals = optional_h2s(right_name)

    anchor_errors ++
      Enum.flat_map(optionals, fn text ->
        indexes = indexes_of_normalized(h2s, text)
        optional_position_errors(text, indexes, fit, faq)
      end)
  end

  # Under normalized matching, a stray-character variant of an anchor
  # is a second match the exact required scan does not see (it counts
  # the anchor once and stays quiet), so a multi-match anchor must
  # fail the page HERE: the quiet clause below would otherwise read it
  # as a duplicated anchor the required rule already failed and go
  # silent, disarming the position check. The exact-duplicate shape
  # earns both this error and the required rule's own, which is
  # cosmetic.
  defp anchor_duplication_errors(indexes, text) do
    if length(indexes) > 1 do
      ["H2 heading \"#{text}\" appears more than once"]
    else
      []
    end
  end

  # An optional section is legal only between "Which one fits" and the
  # FAQ heading. With an anchor missing, exactly duplicated, or
  # normalized-duplicated, the required rules or the anchor's own
  # duplication error already fail the page, so this stays quiet.
  defp optional_position_errors(_text, [], _fit, _faq), do: []

  defp optional_position_errors(text, indexes, [fit], [faq]) do
    outside = Enum.any?(indexes, fn index -> index < fit or index > faq end)

    if outside do
      [
        "optional H2 heading \"#{text}\" is only allowed between \"Which one fits\" and \"#{@faq_heading}\""
      ]
    else
      []
    end
  end

  defp optional_position_errors(_text, _indexes, _fit, _faq), do: []

  defp indexes_of(h2s, text) do
    for {heading, index} <- h2s, heading == text, do: index
  end

  # The optional headings and the two anchors all match the raw scan on
  # their normalized text, consistently with the membership rule: a
  # heading carrying a stray character is accepted there, and the
  # position check must find it too — an exact-match scan would skip
  # it and an out-of-slot optional would pass. A single stray
  # character on an anchor still fails the page through the required
  # rules (its exact scan reports the heading missing), and a stray
  # DUPLICATE fails it through the anchor's own duplication error
  # above — both doors closed, whichever spelling the anchor carries.
  defp indexes_of_normalized(h2s, text) do
    normalized = normalized_heading_text(text)

    for {heading, index} <- h2s,
        normalized_heading_text(heading) == normalized,
        do: index
  end

  defp h2_headings(body) do
    lines =
      body
      |> String.split("\n")
      |> unfenced_lines()

    lines
    |> Enum.with_index()
    |> Enum.flat_map(fn {line, index} ->
      if h2_line?(line), do: [{heading_text(line), index}], else: []
    end)
  end

  # "## " with the trailing space — "###" and deeper do not match.
  defp h2_line?(line) do
    trimmed = String.trim_leading(line)
    String.starts_with?(trimmed, "## ")
  end

  defp h3_line?(line) do
    trimmed = String.trim_leading(line)
    String.starts_with?(trimmed, "### ")
  end

  defp heading_text(line) do
    line
    |> String.trim_leading()
    |> String.trim_leading("## ")
    |> String.trim()
  end

  # The heading guard: every heading the page renders is a plain ATX
  # "## " section or a "### " question. The ATX line rules read "## "
  # and "### " lines only, so a heading written any other way — setext
  # (text underlined with = or -), an ATX h1 or h4-h6, or a quoted
  # spelling ("> ## x" parses to a Heading whose raw line carries no
  # #) — renders a real heading while staying invisible to them, and
  # an alternatives section could ride the escape back onto the page.
  # The guard walks the parsed document's Heading nodes (walked once
  # in body_errors/2, shared with the membership rule) and checks
  # level against the raw source line. A heading-looking line inside a
  # fenced block is a CodeBlock node, not a Heading, and a thematic
  # break (---) is a ThematicBreak, so neither reaches here.
  defp heading_guard_errors(headings, body) do
    lines = String.split(body, "\n")
    faq_index = faq_heading_index(lines)

    alternatives_mirror_errors(headings) ++
      spelling_guard_errors(headings, lines, faq_index)
  end

  # The alternatives rejection rides the parsed document - the render
  # truth. The raw-line rules read "## " spellings only, and every
  # fence spelling that desyncs the scanner from the parser (indented
  # markers, info strings, marker runs inside longer or foreign
  # fences) hides a rendered alternatives heading from them. A
  # level-2 Heading node whose text ends in "alternatives" is the
  # promotion itself, whatever it is spelled as, and fails anywhere on
  # the page - the FAQ half included, the .md arm serves the whole
  # body verbatim. Level 1, 3 and deeper keep their owners (the
  # guard's spelling and level rules, h3_errors) - they fail the page
  # already.
  defp alternatives_mirror_errors(headings) do
    for {_line, 2, text} <- headings,
        normalized = normalized_heading_text(text),
        alternatives_heading?(normalized) do
      "H2 heading \"#{normalized}\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"
    end
  end

  defp spelling_guard_errors(headings, lines, faq_index) do
    Enum.flat_map(headings, fn {line, level, text} ->
      if mirror_owned?(level, text) do
        []
      else
        heading_guard_error(line, level, lines, faq_index)
      end
    end)
  end

  # The mirror owns level-2 alternatives headings whatever their
  # spelling - the guard stays out so one heading is one error. The
  # question is the normalized ends-with check, the same one the
  # membership rule skips on.
  defp mirror_owned?(2, text), do: alternatives_heading?(text)
  defp mirror_owned?(_level, _text), do: false

  # sourcepos lines are 1-based into the body, and the FAQ heading's
  # 0-based index doubles as its own 1-based line number, so the prose
  # half is the lines at or before it (the whole body when the FAQ
  # heading is absent), the FAQ heading's own line is the boundary,
  # and the FAQ half is everything after it — where gap content
  # renders nowhere in the HTML but still rides the verbatim .md
  # alternate.
  defp heading_guard_error(line, level, lines, faq_index) do
    cond do
      is_nil(faq_index) or line <= faq_index ->
        prose_heading_error(line, level, Enum.at(lines, line - 1))

      line == faq_index + 1 ->
        # The FAQ heading itself — the line faq_heading_index matched
        # as an ATX "## " line, owned by the required-H2 rules.
        []

      true ->
        faq_heading_error(line, level, Enum.at(lines, line - 1))
    end
  end

  # A prose-half heading must be spelled exactly the way the line
  # rules read it: a trimmed "## " line paired with level 2, or a
  # trimmed "### " line paired with level 3 (a "## " line always
  # parses level 2 and a "### " line always level 3, so prefix and
  # level pair exactly). A hash run with no space is not an ATX
  # spelling: "#Other x" followed by a setext --- underline parses to
  # a level-2 Heading whose source line opens with #, invisible to
  # every line rule, so an opening # alone passes nothing here. List
  # items and blockquotes keep failing: their trimmed lines open with
  # - or >. The h2 rules own level 2 and h3_errors owns level 3 — an
  # ATX h3 in prose keeps its single h3_errors error, so the guard
  # passes it. Everything else fails here.
  defp prose_heading_error(line, level, source_line) do
    trimmed = String.trim_leading(source_line)

    if (String.starts_with?(trimmed, "## ") and level == 2) or
         (String.starts_with?(trimmed, "### ") and level == 3) do
      []
    else
      [
        "heading at line #{line} is not a plain \"## \" ATX heading — comparison pages carry ## sections"
      ]
    end
  end

  # A FAQ-half heading must be spelled exactly as a question line: a
  # trimmed "### " line paired with level 3. A setext or wrong-level
  # heading between questions parses to no FAQ item and renders
  # nowhere in the HTML, but the body is served verbatim on the .md
  # alternate. A heading inside an open answer keeps the answer
  # grammar's error alongside this one.
  defp faq_heading_error(line, level, source_line) do
    trimmed = String.trim_leading(source_line)

    if String.starts_with?(trimmed, "### ") and level == 3 do
      []
    else
      ["heading at line #{line} is not a \"### \" question — the FAQ carries ### questions only"]
    end
  end

  # Every Heading node's level, 1-based source line and rendered
  # text, one walk over the document tree — the same walk shape
  # has_table?/1 uses. The walk descends through containers (a quoted
  # heading is a Heading inside a BlockQuote); headings never nest, so
  # their inline content is not walked for headings.
  defp heading_nodes(nodes) when is_list(nodes) do
    Enum.flat_map(nodes, fn
      %MDEx.Heading{level: level, nodes: inline, sourcepos: %MDEx.Sourcepos{start: {line, _col}}} ->
        [{line, level, inline_text(inline)}]

      %{nodes: nested} ->
        heading_nodes(nested)

      _other ->
        []
    end)
  end

  # coveralls-ignore-start
  # Same leaf-arm stance as has_table?/1: document.nodes is always a
  # list and the walk only recurses into %{nodes: nested}; a non-list
  # reaches this arm only if a future mdex node ships with :nodes nil,
  # where the walk must stop quietly instead of crashing the lint.
  defp heading_nodes(_other), do: []
  # coveralls-ignore-stop

  # The rendered text of a heading's inline nodes, the same flatten
  # FluxVale.Docs.Faq's inline_text does for question headings: Text
  # and Code literals joined, container nodes recursed, breaks and
  # non-text inline nodes to nothing, so the FAQ reducer and this
  # guard cannot disagree about a heading's words.
  defp inline_text(nodes) do
    Enum.map_join(nodes, " ", fn
      %MDEx.Text{literal: literal} ->
        literal

      %MDEx.Code{literal: literal} ->
        literal

      # coveralls-ignore-start
      # ATX and setext headings are single-line blocks, so no break or
      # inline-markup node reaches this walk (comrak renders no text
      # for inline HTML and images in a heading). The arms exist so a
      # future mdex inline node degrades to empty text instead of
      # crashing the lint - the FAQ reducer's leaf-arm stance.
      %MDEx.SoftBreak{} ->
        " "

      %MDEx.LineBreak{} ->
        " "

      %MDEx.HtmlInline{} ->
        ""

      %MDEx.Image{} ->
        ""

      # coveralls-ignore-stop

      %{nodes: nested} ->
        inline_text(nested)

      # coveralls-ignore-start
      # The leaf arm: every inline node the enabled grammar produces
      # inside a heading is enumerated above or carries :nodes, so
      # nothing reaches it. It exists so a future mdex node type
      # degrades to empty text instead of crashing the lint.
      _leaf ->
        ""
        # coveralls-ignore-stop
    end)
  end

  defp faq_heading_line?(line) do
    trimmed = String.trim_leading(line)
    h2_line?(trimmed) and heading_text(trimmed) == @faq_heading
  end

  # Fence-aware heading scan: a "## " or "### " line inside a fenced
  # code block is literal code, not a rendered heading, so the heading
  # scanners skip fenced lines. faq_split keeps its prose half intact
  # and only skips fences while looking for the split heading, so the
  # index walks the raw lines with a fence flag instead.
  defp faq_heading_index(lines), do: faq_heading_index(lines, false, 0)

  defp faq_heading_index([], _in_fence, _index), do: nil

  defp faq_heading_index([line | rest], in_fence, index) do
    cond do
      fence_line?(line) -> faq_heading_index(rest, not in_fence, index + 1)
      in_fence -> faq_heading_index(rest, in_fence, index + 1)
      faq_heading_line?(line) -> index
      true -> faq_heading_index(rest, in_fence, index + 1)
    end
  end

  defp unfenced_lines(lines), do: unfenced_lines(lines, false, [])

  defp unfenced_lines([], _in_fence, acc), do: Enum.reverse(acc)

  defp unfenced_lines([line | rest], in_fence, acc) do
    cond do
      fence_line?(line) -> unfenced_lines(rest, not in_fence, acc)
      in_fence -> unfenced_lines(rest, in_fence, acc)
      true -> unfenced_lines(rest, in_fence, [line | acc])
    end
  end

  # The fence shape the scanner reads, matched to the parser: three or
  # more backticks whose info string carries no backtick (CommonMark
  # never opens a backtick fence whose info string contains one, so a
  # triple-backtick wrapper with a backticked info string renders as
  # text and the heading after it is real), or three or more tildes
  # with any info string (the spec lets tilde info strings carry
  # backticks and tildes); either indented at most three spaces, since
  # a deeper indent is indented-code content, not a fence. A tighter
  # tilde arm loses both ways: an opener the scanner cannot see (a
  # tilde-info fence, which the parser still renders as code) toggles
  # nothing, and a bare closer later in the page then hides every live
  # heading after it from the line rules.
  defp fence_line?(line) do
    String.match?(line, ~r/^ {0,3}(`{3,}[^`]*|~{3,}.*)$/)
  end

  defp h3_errors(body) do
    lines = String.split(body, "\n")
    faq_index = faq_heading_index(lines)

    before_lines =
      if faq_index do
        Enum.take(lines, faq_index)
      else
        lines
      end

    before = unfenced_lines(before_lines)

    for {line, _index} <- Enum.with_index(before), h3_line?(line) do
      "H3 heading \"#{heading_text(line)}\" is only allowed under \"#{@faq_heading}\""
    end
  end

  # The FAQ slice rides Docs.Faq, the one parser of the question
  # grammar — the question mark, the empty-answer and answer-markup
  # checks are its errors verbatim, because the loader compiles the
  # answer text from the same parse.
  defp faq_errors(nil, _right_name), do: []

  defp faq_errors(faq_markdown, right_name) do
    case Faq.parse(faq_markdown) do
      {:error, errors} ->
        errors

      {:ok, items} ->
        faq_count_errors(items) ++ first_question_errors(items, right_name)
    end
  end

  defp faq_count_errors(items) do
    count = length(items)

    if count in @faq_min..@faq_max do
      []
    else
      ["a comparison page needs #{@faq_min} to #{@faq_max} FAQ questions (#{count})"]
    end
  end

  defp first_question_errors(items, right_name) do
    expected = "What are the alternatives to #{right_name}?"

    if is_binary(right_name) and items != [] and hd(items).question != expected do
      ["the first FAQ question must be \"#{expected}\""]
    else
      []
    end
  end

  # The feature table is frontmatter data — a stray body table fails.
  defp table_errors(body) do
    document = Markdown.document(body)

    if has_table?(document.nodes) do
      ["no markdown table is allowed in the body — the feature table lives in the frontmatter"]
    else
      []
    end
  end

  defp has_table?(nodes) when is_list(nodes) do
    Enum.any?(nodes, fn
      %MDEx.Table{} -> true
      %{nodes: nested} -> has_table?(nested)
      _other -> false
    end)
  end

  # coveralls-ignore-start
  # document.nodes is always a list and the walk only recurses into
  # %{nodes: nested} — a non-list reaches this arm only if a future
  # mdex node ships with :nodes nil, where the walk must stop quietly
  # instead of crashing the lint (the docs FAQ reducer's leaf-arm
  # stance).
  defp has_table?(_other), do: false
  # coveralls-ignore-stop

  # ---- Copy: em dashes and semicolons, body prose ----

  # Code spans and fenced blocks are excluded — the rule is grep-able
  # on the words a reader sees, not on code samples.
  defp body_copy_errors(body) do
    document = Markdown.document(body)
    text_copy_errors(document.nodes)
  end

  defp text_copy_errors(nodes) do
    Enum.flat_map(nodes, fn
      %MDEx.Text{literal: literal} -> banned_copy_errors(literal, "body text")
      %MDEx.Code{} -> []
      %MDEx.CodeBlock{} -> []
      %{nodes: nested} -> text_copy_errors(nested)
      _other -> []
    end)
  end

  # ---- The one-competitor domain rules (#1024) ----

  # Every outbound link in the body — the FAQ answers included, one
  # walk over the whole document — and every sources url must land on
  # FluxVale's own domain or the competitor's, subdomains included.
  # Links and images both ride the same check: an image renders a live
  # third-party asset on the page exactly as a link renders a live
  # third-party target. Outbound means an http(s) url with a host, or
  # the protocol-relative //host form: it parses a host with no scheme
  # of its own and the browser resolves the scheme against the page,
  # so it is outbound too. mailto:, fragments and relative paths carry
  # no third-party host and pass. With the pair's right url missing or
  # hostless the pair rules already fail the page, so both domain
  # rules stay quiet.
  defp link_domain_errors(attrs, body) do
    document = Markdown.document(body)
    urls = outbound_urls(document.nodes)
    anchors = allowed_anchors(attrs)
    url_domain_errors(urls, anchors, &link_domain_message/2)
  end

  defp source_domain_errors(sources, attrs) do
    anchors = allowed_anchors(attrs)
    urls = source_urls(sources)
    url_domain_errors(urls, anchors, &source_domain_message/2)
  end

  # Sources whose url does not parse ride the existing url_errors —
  # only well-formed strings reach the domain check here.
  defp source_urls(sources) do
    for %{"url" => url} <- sources, is_binary(url), do: url
  end

  defp url_domain_errors(_urls, nil, _message), do: []

  defp url_domain_errors(urls, anchors, message) do
    Enum.flat_map(urls, fn url -> off_domain_errors(url, anchors, message) end)
  end

  defp off_domain_errors(url, anchors, message) do
    normalized = normalize_slashed_scheme(url)
    uri = URI.parse(normalized)

    if outbound_host?(uri) and not host_allowed?(uri.host, anchors) do
      [message.(url, anchors)]
    else
      []
    end
  end

  # WHATWG parsing for special schemes skips extra slashes after the
  # authority opener, so a browser resolves https:///elest.io/ to
  # elest.io even though URI.parse hands back an empty host and the
  # raw parse would skip the check. Collapsing the run to exactly two
  # slashes before parsing puts the host where the check looks; a
  # well-formed two-slash url is unchanged. Case-insensitive because
  # URI.parse downcases the scheme - an uppercase scheme must
  # normalize exactly like its lowercase spelling.
  defp normalize_slashed_scheme(url) do
    String.replace(url, ~r/^(https?):\/+/i, "\\1://")
  end

  # A parsed host whose scheme is http(s) or absent: among schemeless
  # urls only the protocol-relative //host form parses a host, so this
  # admits exactly that alongside http(s). The pair's own base keeps
  # its http(s)-only test — url_errors already fails non-http(s) pair
  # urls.
  defp outbound_host?(uri) do
    host = uri.host
    is_binary(host) and host != "" and (uri.scheme in ["http", "https"] or is_nil(uri.scheme))
  end

  # The anchor domains a page's links may land on: FluxVale's own and
  # the competitor's, or nil when the pair's right url is missing or
  # hostless (the pair errors already fail the page, so the domain
  # rules stay quiet — the derived-rules-stay-quiet pattern).
  defp allowed_anchors(attrs) do
    right_anchor = pair_right_anchor(attrs)

    if right_anchor do
      [left_anchor(), right_anchor]
    else
      nil
    end
  end

  defp left_anchor do
    uri = URI.parse(@left_url)
    anchor_domain(uri.host)
  end

  defp pair_right_anchor(attrs) do
    case attrs["pair"] do
      %{"right" => %{"url" => url}} when is_binary(url) ->
        uri = URI.parse(url)

        if http_with_host?(uri) do
          anchor_domain(uri.host)
        else
          nil
        end

      _other ->
        nil
    end
  end

  defp http_with_host?(uri) do
    uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != ""
  end

  # The anchor a side's links must stay on: the side's own host with a
  # leading "www." label stripped ("www.pikapods.com" ->
  # "pikapods.com", "repocloud.io" -> "repocloud.io"). No label
  # arithmetic on purpose: deriving a base from the last labels of a
  # host on a multi-label suffix (co.uk out of www.something.co.uk)
  # would let every host under the suffix through, so the rule anchors
  # on the side's own host and fails closed — other.co.uk under a
  # www.something.co.uk pair fails. Hosts are case-insensitive
  # (RFC 3986), so the anchor is downcased. A host passes when it
  # equals the anchor or is one of its subdomains, so
  # help.pikapods.com passes and pikapods.com.evil.io fails.
  defp anchor_domain(host) do
    downcased = String.downcase(host)
    String.replace_prefix(downcased, "www.", "")
  end

  defp host_allowed?(host, anchors) do
    Enum.any?(anchors, fn anchor -> host_on_domain?(host, anchor) end)
  end

  defp host_on_domain?(host, anchor) do
    host = String.downcase(host)
    host == anchor or String.ends_with?(host, "." <> anchor)
  end

  defp link_domain_message(url, anchors) do
    "the link to #{url} #{allowed_domains_clause(anchors)}"
  end

  defp source_domain_message(url, anchors) do
    "the source url #{url} #{allowed_domains_clause(anchors)}"
  end

  defp allowed_domains_clause([left, right]) do
    "must be on #{left} or #{right} — a comparison page compares FluxVale with one competitor and links no other product"
  end

  # Every MDEx.Link and MDEx.Image url in the parsed document, the
  # same walk shape has_table?/1 and text_copy_errors/1 use. Links
  # inside code spans or fenced blocks are not Link nodes and pass
  # naturally.
  defp outbound_urls(nodes) when is_list(nodes) do
    Enum.flat_map(nodes, fn
      %MDEx.Link{url: url, nodes: nested} ->
        [url | outbound_urls(nested)]

      %MDEx.Image{url: url} ->
        [url]

      %{nodes: nested} ->
        outbound_urls(nested)

      _other ->
        []
    end)
  end

  # coveralls-ignore-start
  # Same leaf-arm stance as has_table?/1: document.nodes is always a
  # list and the walk only recurses into %{nodes: nested}; a non-list
  # reaches this arm only if a future mdex node ships with :nodes nil,
  # where the walk must stop quietly instead of crashing the lint.
  defp outbound_urls(_other), do: []
  # coveralls-ignore-stop

  defp count_errors(count, low, high, label) do
    if count in low..high do
      []
    else
      ["#{label} must be #{low} to #{high} (#{count})"]
    end
  end
end
