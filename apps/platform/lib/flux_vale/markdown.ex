defmodule FluxVale.Markdown do
  @moduledoc """
  Shared markdown mechanics for the two content lanes — the blog
  (ADR-00025 §1) and the public docs (ADR-0044): the frontmatter split
  (a YAML mapping block delimited by `---` lines) and the one mdex
  render configuration both loaders render bodies with. One markdown
  grammar, two content trees — the lanes differ in shape rules (lint),
  never in markdown.
  """

  alias MDEx

  # The one mdex configuration: `render/1` renders with it,
  # `document/1` parses with it, so a grammar check or text reducer
  # sees exactly the document the renderer renders.
  @extension_options [
    table: true,
    strikethrough: true,
    tasklist: true,
    autolink: true,
    # Empty prefix: GitHub-parity heading ids (a non-empty prefix
    # desyncs the id from the anchor href).
    header_id_prefix: ""
  ]

  @doc """
  Splits one markdown file into its frontmatter map (string keys, raw
  YAML values) and the markdown body. `{:error, reason}` for a missing
  or malformed frontmatter block or invalid YAML.
  """
  @spec parse_file(Path.t()) ::
          {:ok, %{required(String.t()) => term()}, String.t()} | {:error, String.t()}
  def parse_file(path) do
    path
    |> File.read!()
    |> parse()
  end

  @doc """
  Splits markdown contents into frontmatter and body. `{:error,
  reason}` for a missing or malformed frontmatter block or invalid
  YAML.
  """
  @spec parse(String.t()) ::
          {:ok, %{required(String.t()) => term()}, String.t()} | {:error, String.t()}
  def parse("---" <> rest = contents) do
    case String.split(rest, ["\n---\n", "\n---\r\n", "\n---"], parts: 2) do
      [frontmatter, body] ->
        case YamlElixir.read_from_string(frontmatter) do
          {:ok, attrs} when is_map(attrs) -> {:ok, attrs, body}
          {:ok, _other} -> {:error, "frontmatter must be a YAML mapping"}
          {:error, error} -> {:error, "invalid YAML frontmatter: #{Exception.message(error)}"}
        end

      _no_closing_delimiter ->
        {:error, "missing closing --- delimiter (#{inspect(String.slice(contents, 0, 20))}…)"}
    end
  end

  def parse(_not_delimited) do
    {:error, "missing frontmatter (must open with a --- block)"}
  end

  @doc """
  Renders a markdown body to HTML once, at load: CommonMark + GFM
  tables/strikethrough/tasklist/autolink — comrak's safe default (raw
  HTML in bodies never reaches the DOM), no client-side highlighting.
  Headings carry GitHub-style ids, so fragment links resolve.
  """
  @spec render(String.t()) :: String.t()
  def render(body) do
    MDEx.to_html!(body, extension: @extension_options)
  end

  @doc """
  Parses a markdown body to its mdex AST with the configuration
  `render/1` renders, so grammar checks and text reducers see exactly
  the document the renderer would render (the docs FAQ extractor's
  seam, #962).
  """
  # The return is an %MDEx.Document{} struct. The type is not spelled
  # MDEx.Document.t/0: mdex's own types reference Lumis.options/0, an
  # optional mdex dependency this app does not compile, and any spec
  # spelling the remote type sends dialyzer into that unknown type.
  @spec document(String.t()) :: struct()
  def document(body) do
    # The loaders render bodies at boot, so their markdown parses by
    # construction; a parse error here is an authoring bug the lint
    # catches first.
    MDEx.parse_document!(body, extension: @extension_options)
  end
end
