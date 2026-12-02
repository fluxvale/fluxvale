defmodule FluxValeWeb.LlmsFullTxtTest do
  @moduledoc false

  # The /llms-full.txt builder (#962) over fixture pages — the corpus
  # branches (H1 passthrough vs frontmatter prepend) the real content
  # can't cover, since every page today carries its title only in the
  # frontmatter.

  # async: false — the fixtures replace the :persistent_term docs set
  # and restore the real content on exit.
  use ExUnit.Case, async: false

  import TestSupport.DocsFixtures

  alias FluxVale.Docs.Loader
  alias FluxValeWeb.LlmsFullTxt

  setup context do
    dir = content_dir(context.test)
    Loader.load!(dir)

    on_exit(fn -> Loader.load!() end)
    {:ok, dir: dir}
  end

  test "the header says what the file is and points at /llms.txt" do
    body = LlmsFullTxt.build()

    assert body =~ "# FluxVale: the complete docs corpus"
    assert body =~ "`/llms.txt` is the site map and the agent quickstart"
  end

  test "frontmatter is stripped; title and description are prepended when the body has no H1", %{
    dir: dir
  } do
    write_page!(dir, "guides", "plain-page", page_frontmatter("plain-page"), "The body.")

    :ok = Loader.load!(dir)
    body = LlmsFullTxt.build()

    refute body =~ "title: Page plain-page"
    assert body =~ "# Page plain-page\n\nA test page about plain-page.\n\nThe body."
  end

  test "a page whose body opens with an H1 stands as-is", %{dir: dir} do
    write_page!(dir, "guides", "h1-page", page_frontmatter("h1-page"), "# Own H1\n\nBody.")

    :ok = Loader.load!(dir)
    body = LlmsFullTxt.build()

    assert body =~ "# Own H1\n\nBody."
    refute body =~ "# Page h1-page"
  end

  test "one --- separates pages, in section order then page order", %{dir: dir} do
    # Declared order must differ from alphabetical or the test cannot
    # tell them apart: getting-started is the FIRST declared section
    # but sorts third alphabetically, automation is declared fourth
    # and sorts first — an alphabetically sorting loader would flip
    # these two and fail the assertion.
    write_page!(dir, "getting-started", "a-page", page_frontmatter("a-page"), "First body.")
    write_page!(dir, "automation", "z-page", page_frontmatter("z-page"), "Second body.")

    :ok = Loader.load!(dir)

    # Declared section order (getting-started before automation) with
    # exactly one `---` between the two page blocks.
    assert LlmsFullTxt.build() =~ "First body.\n\n---\n\n# Page z-page"
  end
end
