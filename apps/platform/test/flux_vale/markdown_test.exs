defmodule FluxVale.MarkdownTest do
  @moduledoc false

  # Pure rendering — no DB, no conn.
  use ExUnit.Case, async: true

  alias FluxVale.Markdown

  test "headings render with GitHub-style ids and anchor links" do
    html = Markdown.render("### Wire a Cloudflare domain end to end")

    assert html =~ ~s(<h3 id="wire-a-cloudflare-domain-end-to-end">)

    # The anchor is EMPTY — no glyph, no text — pinned verbatim.
    assert html =~
             ~s(<a href="#wire-a-cloudflare-domain-end-to-end") <>
               ~s( aria-label="Link to heading 'Wire a Cloudflare domain end to end'") <>
               ~s( data-heading-content="Wire a Cloudflare domain end to end") <>
               ~s( class="anchor"></a>)
  end

  test "the slugger lowercases, drops punctuation and apostrophes" do
    assert Markdown.render("# What's New?") =~ ~s(id="whats-new")
    assert Markdown.render("## Foo. Bar? Baz!") =~ ~s(id="foo-bar-baz")
  end

  test "duplicate headings get numbered suffixes" do
    html = Markdown.render("## Examples\n\n## Examples\n\n## Examples")

    assert html =~ ~s(id="examples")
    assert html =~ ~s(id="examples-1")
    assert html =~ ~s(id="examples-2")
  end
end
