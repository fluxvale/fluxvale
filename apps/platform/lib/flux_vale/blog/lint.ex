defmodule FluxVale.Blog.Lint do
  @moduledoc """
  The content lint (ADR-00025 §1: "a mix task validates frontmatter so
  agent-authored posts fail CI loudly"): every `*.md` under the
  content directory must carry parseable YAML frontmatter with the
  required fields; a post's slug equals its filename stem; slugs are
  unique; an `og_image` must resolve to a shipped static file that is
  a 1200x630 PNG at most 300 KB (#962, the rule in
  `FluxValeWeb.OgImages`). `mix blog.lint` (in `mix ci`) is the
  caller — invalid content cannot merge, and
  `FluxVale.Blog.Loader.load!/1` re-checks at boot so it cannot deploy
  either.

  Frontmatter parsing lives in `FluxVale.Markdown` (shared with the
  docs lane since ADR-0044); the shape rules above are this module's.
  """

  alias FluxVale.Markdown
  alias FluxValeWeb.OgImages

  @known_fields ~w(title description date slug author draft og_image tags)
  @required_fields ~w(title description date slug author)
  @string_fields ~w(title description slug author)
  @slug_format ~r/^[a-z0-9]+(?:-[a-z0-9]+)*$/

  @doc """
  Lints a content directory: frontmatter present and well-formed with
  the required fields, slug equal to the filename stem, `og_image`
  resolving to a shipped static file. `:ok` or every failure, one
  message each, prefixed with the file it came from.

  No cross-file duplicate-slug rule: `slug` must equal the filename
  stem, so two files sharing a slug necessarily fail that rule in at
  least one of them — a duplicate can never pass this lint.
  """
  @spec check(Path.t()) :: :ok | {:error, [String.t()]}
  def check(dir) do
    static_root = Application.app_dir(:flux_vale, "priv/static")
    paths = file_paths(dir)

    file_errors = validate_files(paths, static_root)

    if file_errors == [], do: :ok, else: {:error, file_errors}
  end

  @doc """
  The `*.md` files of a content directory, sorted — one stable post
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
  Splits one post file into its frontmatter map (string keys, raw YAML
  values) and the markdown body. `{:error, reason}` for a missing or
  malformed frontmatter block or invalid YAML.

  The split itself lives in `FluxVale.Markdown` since ADR-0044 gave
  the docs lane the same grammar — this keeps the blog's public seam
  stable while both lanes parse identically.
  """
  @spec parse(Path.t()) ::
          {:ok, %{required(String.t()) => term()}, String.t()} | {:error, String.t()}
  def parse(path), do: Markdown.parse_file(path)

  defp validate_files(paths, static_root) do
    Enum.reduce(paths, [], fn path, errors ->
      case validate_file(path, static_root) do
        {:ok, _attrs} -> errors
        {:error, file_errors} -> errors ++ file_errors
      end
    end)
  end

  defp validate_file(path, static_root) do
    stem = Path.basename(path, ".md")

    case parse(path) do
      {:error, reason} ->
        {:error, ["#{Path.basename(path)}: #{reason}"]}

      {:ok, attrs, _body} ->
        errors =
          required_field_errors(attrs) ++
            string_field_errors(attrs) ++
            date_errors(attrs) ++
            slug_errors(attrs, stem) ++
            boolean_field_errors(attrs) ++
            og_image_errors(attrs, static_root) ++
            tags_errors(attrs) ++
            unknown_field_errors(attrs)

        if errors == [] do
          {:ok, attrs}
        else
          {:error, Enum.map(errors, &"#{Path.basename(path)}: #{&1}")}
        end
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

  defp date_errors(attrs) do
    case attrs["date"] do
      nil ->
        []

      value when is_binary(value) ->
        iso_date_errors(value)

      _other ->
        ["\"date\" must be a YYYY-MM-DD date"]
    end
  end

  # yaml_elixir returns dates as strings (quoted or not — probed), so
  # the lint sees binaries only; anything else is a type error above.
  defp iso_date_errors(value) do
    case Date.from_iso8601(value) do
      {:ok, %Date{}} -> []
      {:error, _reason} -> ["\"date\" must be a YYYY-MM-DD date"]
    end
  end

  defp slug_errors(attrs, stem) do
    case attrs["slug"] do
      nil ->
        []

      slug when is_binary(slug) ->
        slug_format_errors(slug, stem)

      _other ->
        ["\"slug\" must be a string"]
    end
  end

  defp slug_format_errors(slug, stem) do
    cond do
      not (slug =~ @slug_format) ->
        ["\"slug\" must be lowercase words joined by single hyphens (#{slug})"]

      slug != stem ->
        ["\"slug\" (#{slug}) must equal the filename stem (#{stem})"]

      true ->
        []
    end
  end

  defp boolean_field_errors(attrs) do
    case attrs["draft"] do
      nil -> []
      true -> []
      false -> []
      _other -> ["\"draft\" must be a boolean"]
    end
  end

  defp og_image_errors(attrs, static_root) do
    case attrs["og_image"] do
      nil ->
        []

      path when is_binary(path) ->
        resolved = Path.join(static_root, path)
        # Normalize before the existence check: a relative `..` walk
        # (e.g. /images/../../etc/passwd) must not resolve outside the
        # static root and pass (hostile review #326 — hygiene, the
        # author is repo-committed anyway).
        expanded = Path.expand(resolved)

        cond do
          not String.starts_with?(path, "/") ->
            ["\"og_image\" must be an app-absolute path like /images/x.png (#{path})"]

          not String.starts_with?(expanded, Path.expand(static_root)) ->
            ["\"og_image\" must resolve inside the static root (#{path})"]

          not File.exists?(expanded) ->
            ["\"og_image\" does not resolve to a shipped static file (#{path})"]

          # exists? is also true for directories: a dropped-filename
          # og_image (e.g. /images/catalog) must lint, not crash.
          not File.regular?(expanded) ->
            ["\"og_image\" must resolve to a file, not a directory (#{path})"]

          true ->
            # The #962 rule (FluxValeWeb.OgImages): a post image is a
            # card, not any image — 1200x630 PNG, at most 300 KB.
            file_errors(expanded, path)
        end

      _other ->
        ["\"og_image\" must be a string"]
    end
  end

  # The file checks for an existing, in-root og_image. Signature first
  # (a shipped SVG or README is not a card), then the IHDR geometry,
  # then the weight — every arm names the path.
  defp file_errors(expanded, path) do
    bytes = File.read!(expanded)

    cond do
      not png?(bytes) ->
        ["\"og_image\" must be a PNG (#{path})"]

      dimensions(bytes) != {OgImages.card_width(), OgImages.card_height()} ->
        [
          "\"og_image\" must be a #{OgImages.card_width()}x#{OgImages.card_height()} PNG (#{path})"
        ]

      byte_size(bytes) > OgImages.max_bytes() ->
        ["\"og_image\" must be at most #{div(OgImages.max_bytes(), 1024)} KB (#{path})"]

      true ->
        []
    end
  end

  @png_signature <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>>

  defp png?(<<@png_signature, _rest::binary>>), do: true
  defp png?(_bytes), do: false

  # IHDR: width and height sit at bytes 16..24, big-endian. A
  # signature-valid file too short to carry IHDR is corrupt — not the
  # card's geometry either way.
  defp dimensions(bytes) when byte_size(bytes) >= 24 do
    <<_header::binary-size(16), width::integer-size(32), height::integer-size(32), _rest::binary>> =
      bytes

    {width, height}
  end

  defp dimensions(_bytes), do: :corrupt

  defp tags_errors(attrs) do
    case attrs["tags"] do
      nil ->
        []

      tags when is_list(tags) ->
        if Enum.all?(tags, &is_binary/1) do
          []
        else
          ["\"tags\" must be a list of strings"]
        end

      _other ->
        ["\"tags\" must be a list of strings"]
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
end
