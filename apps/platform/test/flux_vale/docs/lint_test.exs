defmodule FluxVale.Docs.LintTest do
  @moduledoc false

  use ExUnit.Case, async: true

  import TestSupport.DocsFixtures

  alias FluxVale.Docs.Lint

  setup context do
    dir = content_dir(context.test)
    {:ok, dir: dir}
  end

  describe "check/1" do
    test "a valid directory passes", %{dir: dir} do
      write_page!(dir, "guides", "valid-page", page_frontmatter("valid-page"))

      assert :ok = Lint.check(dir)
    end

    test "a second known section passes", %{dir: dir} do
      write_page!(dir, "help", "valid-faq", page_frontmatter("valid-faq"))

      assert :ok = Lint.check(dir)
    end

    test "missing frontmatter is reported", %{dir: dir} do
      page_path = Path.join(dir, "guides/no-front.md")

      page_path
      |> Path.dirname()
      |> File.mkdir_p!()

      File.write!(page_path, "Just a body, no frontmatter.\n")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "guides/no-front.md"
      assert error =~ "missing frontmatter"
    end

    test "an unterminated frontmatter block is reported", %{dir: dir} do
      page_path = Path.join(dir, "guides/unterminated.md")

      page_path
      |> Path.dirname()
      |> File.mkdir_p!()

      File.write!(page_path, "---\ntitle: Dangling\n")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "closing ---"
    end

    test "invalid YAML is reported", %{dir: dir} do
      page_path = Path.join(dir, "guides/bad-yaml.md")

      page_path
      |> Path.dirname()
      |> File.mkdir_p!()

      File.write!(page_path, "---\ntitle: [unclosed\n---\n\nBody\n")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "invalid YAML"
    end

    test "each missing required field is named", %{dir: dir} do
      page_path = Path.join(dir, "guides/sparse.md")

      page_path
      |> Path.dirname()
      |> File.mkdir_p!()

      File.write!(page_path, "---\ntitle: Only a title\n---\n\nBody\n")

      assert {:error, errors} = Lint.check(dir)

      for field <- ["description", "order", "slug"] do
        assert Enum.any?(errors, &(&1 =~ "missing required field \"#{field}\""))
      end
    end

    test "a non-integer order is rejected", %{dir: dir} do
      ordered_base = page_frontmatter("ordered")
      ordered = List.replace_at(ordered_base, 2, "order: first")
      write_page!(dir, "guides", "ordered", ordered)

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ ~s("order" must be an integer)
    end

    test "a non-string title is rejected", %{dir: dir} do
      typed_base = page_frontmatter("typed")
      typed = List.replace_at(typed_base, 0, "title: 42")
      write_page!(dir, "guides", "typed", typed)

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ ~s("title" must be a string)
    end

    test "a non-string slug is rejected", %{dir: dir} do
      slugged_base = page_frontmatter("slugged")
      slugged = List.replace_at(slugged_base, 3, "slug: [slugged]")
      write_page!(dir, "guides", "slugged", slugged)

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ ~s("slug" must be a string)))
    end

    test "a slug that is not the filename stem is rejected", %{dir: dir} do
      write_page!(dir, "guides", "wrong-file", page_frontmatter("different-slug"))

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "must equal the filename stem"
    end

    test "a malformed slug is rejected", %{dir: dir} do
      write_page!(dir, "guides", "Bad_Slug", page_frontmatter("Bad_Slug"))

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "must be lowercase words joined by single hyphens"
    end

    test "unknown fields are rejected with the allowed list", %{dir: dir} do
      spicy = page_frontmatter("spicy", ["subtitle: Extra"])
      write_page!(dir, "guides", "spicy", spicy)

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "unknown field(s) subtitle"
      assert error =~ "allowed: title, description, order, slug, faq"
    end

    test "every error names its file", %{dir: dir} do
      page_path = Path.join(dir, "guides/broken.md")

      page_path
      |> Path.dirname()
      |> File.mkdir_p!()

      File.write!(page_path, "---\ntitle: Broken\n---\n\nBody\n")

      assert {:error, errors} = Lint.check(dir)
      assert Enum.all?(errors, &String.starts_with?(&1, "guides/broken.md:"))
    end
  end

  describe "check/1 boundary (ADR-0044 §6)" do
    test "a root-level markdown file is rejected", %{dir: dir} do
      stray_path = Path.join(dir, "index.md")
      File.write!(stray_path, "---\ntitle: Stray\n---\n\nBody\n")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "index.md"
      assert error =~ "known section"
    end

    test "an unknown section directory is rejected", %{dir: dir} do
      write_page!(dir, "pricing-notes", "secret", page_frontmatter("secret"))

      assert {:error, errors} = Lint.check(dir)
      # Both the directory and the page inside it are boundary failures.
      assert Enum.any?(errors, &(&1 =~ "pricing-notes: unexpected directory"))
      assert Enum.any?(errors, &(&1 =~ "pricing-notes/secret.md"))
      assert Enum.all?(errors, &(&1 =~ "known section"))
    end

    test "a nested directory inside a section is rejected", %{dir: dir} do
      write_page!(dir, "guides/sub", "nested", page_frontmatter("nested"))

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "guides/sub: unexpected directory"))
      assert Enum.any?(errors, &(&1 =~ "guides/sub/nested.md"))
    end

    test "an empty stray directory is rejected even with no file inside", %{dir: dir} do
      stray_dir = Path.join(dir, "adr-drafts")
      File.mkdir_p!(stray_dir)

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "adr-drafts: unexpected directory"
    end

    test "a dotfile is rejected (editor droppings must not ride the sync)", %{dir: dir} do
      guides_dir = Path.join(dir, "guides")
      File.mkdir_p!(guides_dir)
      store_path = Path.join(guides_dir, ".DS_Store")
      File.write!(store_path, "junk")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "guides/.DS_Store"
      assert error =~ "known section"
    end

    test "a hidden directory is rejected", %{dir: dir} do
      write_page!(dir, ".hidden", "secret", page_frontmatter("secret"))

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ ".hidden: unexpected directory"))
    end

    test "a non-markdown file is rejected", %{dir: dir} do
      guides_dir = Path.join(dir, "guides")
      File.mkdir_p!(guides_dir)
      notes_path = Path.join(guides_dir, "notes.txt")
      File.write!(notes_path, "not a page")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "guides/notes.txt"
    end
  end

  describe "check/1 faq pages (#962)" do
    test "a faq page with question headings and plain answers passes", %{dir: dir} do
      body = """
      ### How do I get an account?

      Write to [support](mailto:support@fluxvale.com). The name is `free` and **stays** so.

      ### Is there a free tier?

      Yes.
      """

      write_page!(dir, "help", "faq-page", page_frontmatter("faq-page", ["faq: true"]), body)

      assert :ok = Lint.check(dir)
    end

    test "a faq page needs at least one question heading", %{dir: dir} do
      write_page!(
        dir,
        "help",
        "faq-page",
        page_frontmatter("faq-page", ["faq: true"]),
        "Just prose.\n"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~ "help/faq-page.md: a faq page needs at least one \"### \" question heading"
    end

    test "a question heading without a question mark is reported", %{dir: dir} do
      body = "### How to top up\n\nWrite to support.\n"
      write_page!(dir, "help", "faq-page", page_frontmatter("faq-page", ["faq: true"]), body)

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "must end in a question mark (How to top up)"
    end

    test "an empty answer is reported", %{dir: dir} do
      body = "### Is there an API?\n"
      write_page!(dir, "help", "faq-page", page_frontmatter("faq-page", ["faq: true"]), body)

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "the answer to \"Is there an API?\" is empty"
    end

    test "disallowed answer blocks are reported by name", %{dir: dir} do
      cases = [
        {"a list", "- one\n- two\n"},
        {"a table", "| a | b |\n| - | - |\n| 1 | 2 |\n"},
        {"an image", "![alt](/img.png)\n"},
        {"a code block", "```\ncode\n```\n"},
        {"raw HTML", "<div>no</div>\n"},
        {"a heading", "Some text\n===\n"}
      ]

      for {name, answer} <- cases do
        write_page!(
          dir,
          "help",
          "faq-page",
          page_frontmatter("faq-page", ["faq: true"]),
          "### A question?\n\n#{answer}"
        )

        assert {:error, [error]} = Lint.check(dir)
        assert error =~ "#{name} in the answer to \"A question?\""
      end
    end

    test "a nested heading after a question is reported", %{dir: dir} do
      body = "### Who runs this?\n\nSome prose.\n\n#### Too deep\n\nMore prose.\n"
      write_page!(dir, "help", "faq-page", page_frontmatter("faq-page", ["faq: true"]), body)

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "nested heading in the answer to \"Who runs this?\""
    end

    test "a non-boolean faq field is rejected", %{dir: dir} do
      typed = page_frontmatter("faq-page", ["faq: \"true\""])
      write_page!(dir, "help", "faq-page", typed)

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ ~s("faq" must be a boolean)
    end

    test "the faq grammar does not bind pages without the mark", %{dir: dir} do
      body = "## Sections\n\n- freely listed\n\n| tables | too |\n| - | - |\n| 1 | 2 |\n"
      write_page!(dir, "guides", "loose-page", page_frontmatter("loose-page"), body)

      assert :ok = Lint.check(dir)
    end
  end

  describe "file_paths/1" do
    test "lists only section markdown files, sorted, excluding boundary violations", %{dir: dir} do
      write_page!(dir, "guides", "b-page", page_frontmatter("b-page"))
      write_page!(dir, "guides", "a-page", page_frontmatter("a-page"))
      write_page!(dir, "help", "c-faq", page_frontmatter("c-faq"))
      # Boundary violations the check reports but file_paths skips.
      stray_path = Path.join(dir, "stray.md")
      File.write!(stray_path, "---\ntitle: Stray\n---\n\nBody\n")

      assert Lint.file_paths(dir) == [
               Path.join(dir, "guides/a-page.md"),
               Path.join(dir, "guides/b-page.md"),
               Path.join(dir, "help/c-faq.md")
             ]
    end
  end
end
