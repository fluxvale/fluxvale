defmodule FluxVale.Compare.LoaderTest do
  @moduledoc false

  # async: false — load!/1 publishes to :persistent_term, a global; the
  # fixture tests overwrite it and restore the real content on exit.

  use ExUnit.Case, async: false

  import TestSupport.CompareFixtures

  alias FluxVale.Compare
  alias FluxVale.Compare.Lint
  alias FluxVale.Compare.Loader

  setup context do
    dir = page_dir(context.test)
    Loader.load!(dir)

    on_exit(fn -> Loader.load!() end)
    {:ok, dir: dir}
  end

  describe "load!/1" do
    test "compiles the frontmatter into the page struct", %{dir: dir} do
      write_page!(dir, "pikapods")

      :ok = Loader.load!(dir)
      [page] = Loader.loaded()

      assert page.title ==
               "FluxVale vs PikaPods - Managed Open-Source App Hosting Compared - FluxVale"

      assert page.description =~ "PikaPods alternatives"
      assert page.slug == "pikapods"
      assert page.left_name == "FluxVale"
      assert page.left_url == "https://fluxvale.com"
      assert page.right_name == "PikaPods"
      assert page.verified == ~D[2026-12-04]
      source_path = Path.join(dir, "pikapods.md")
      assert page.source_path == source_path
    end

    test "keeps the frontmatter lists as data — sources, feature_table, further_reading", %{
      dir: dir
    } do
      write_page!(dir, "pikapods")

      :ok = Loader.load!(dir)
      [page] = Loader.loaded()

      assert [%{"label" => "Pricing", "url" => "https://www.example.com/"}] = page.sources

      [%{"name" => first_group, "rows" => first_rows}, %{"name" => "Pricing"}] =
        page.feature_table

      assert first_group == "The platform"
      assert length(first_rows) == 3

      assert [
               %{"title" => "Pricing", "href" => "/pricing"},
               %{"title" => "App catalog", "href" => "/catalog"}
             ] = page.further_reading
    end

    test "splits the body at the FAQ heading and renders the prose once", %{dir: dir} do
      write_page!(dir, "pikapods")

      :ok = Loader.load!(dir)
      [page] = Loader.loaded()

      assert page.body_html =~ ~s(<h2 id="where-they-overlap">)
      assert page.body_html =~ "<strong>Sleep.</strong>"
      assert page.body_html =~ ~s(<h2 id="where-pikapods-goes-further">)
      refute page.body_html =~ "Frequently asked questions"
      refute page.body_html =~ "What are the alternatives to PikaPods?"
    end

    test "compiles faq items with answer_html and answer_text", %{dir: dir} do
      write_page!(dir, "pikapods")

      :ok = Loader.load!(dir)
      [page] = Loader.loaded()

      assert length(page.faq) == 4

      [%{question: question, answer_html: answer_html, answer_text: answer_text} | _rest] =
        page.faq

      assert question == "What are the alternatives to PikaPods?"
      assert answer_html =~ ~s(<a href="https://elest.io/">Elestio</a>)

      assert answer_text ==
               "FluxVale is the alternative compared on this page. Elestio manages many tools."
    end

    test "invalid content stops the load with the offending file named", %{dir: dir} do
      write_source!(dir, "broken.md", "---\ntitle: Broken\n---\n\nBody\n")

      assert_raise ArgumentError,
                   ~r{compare content failed lint.*broken\.md.*missing required field}s,
                   fn ->
                     Loader.load!(dir)
                   end
    end

    test "a missing content root stops the load loudly (the sync never ran)", %{dir: dir} do
      missing = Path.join(dir, "absent")

      assert_raise ArgumentError,
                   ~r{compare content directory missing: .*absent.*mix content\.sync}s,
                   fn ->
                     Loader.load!(missing)
                   end
    end
  end

  describe "reload_if_changed!/1" do
    test "a clean tree is a no-op; a new file reloads", %{dir: dir} do
      write_page!(dir, "first-page", "First Page")
      :ok = Loader.load!(dir)

      assert :ok = Loader.reload_if_changed!(dir)
      assert Enum.map(Loader.loaded(), & &1.slug) == ["first-page"]

      write_page!(dir, "second-page", "Second Page")

      assert :ok = Loader.reload_if_changed!(dir)
      assert Enum.map(Loader.loaded(), & &1.slug) == ["first-page", "second-page"]
    end
  end

  describe "the real content" do
    test "the shipped pikapods page passes the lint and the load" do
      assert :ok = Lint.check(Loader.default_dir())

      :ok = Loader.load!()

      page = Compare.get("pikapods")

      assert page.title ==
               "FluxVale vs PikaPods - Managed Open-Source App Hosting Compared - FluxVale"

      assert page.right_name == "PikaPods"
      assert page.right_url == "https://www.pikapods.com/"
      assert page.verified == ~D[2026-12-04]
      assert length(page.faq) == 4
      assert hd(page.faq).question == "What are the alternatives to PikaPods?"
    end

    test "every frontmatter column of every shipped page is fluxvale and the competitor" do
      :ok = Loader.load!()

      # Column keys ride each page's own slug — the lint pins slug to
      # the slugified right name and the table grammar to fluxvale plus
      # that column, so the shipped set can grow without a new pin.
      for page <- Compare.all_pages(),
          group <- page.feature_table,
          row <- group["rows"] do
        assert Map.keys(row) -- ["feature"] == ["fluxvale", page.slug]
      end
    end
  end

  describe "Compare.markdown/1" do
    test "a pipe in a table cell rides the markdown escape", %{dir: dir} do
      source = break(page_source("pikapods", "PikaPods"), "EU and US", "EU | US")
      write_source!(dir, "pikapods.md", source)

      :ok = Loader.load!(dir)
      page = Compare.get("pikapods")
      markdown = Compare.markdown(page)

      # The GFM escape keeps the row one column per side.
      assert markdown =~ "EU \\| US"
      refute markdown =~ "EU | US"
    end
  end

  describe "FluxVale.Compare — the public seam" do
    test "all_pages/0 and get/1 read the loaded set", %{dir: dir} do
      write_page!(dir, "live-page", "Live Page")

      :ok = Loader.load!(dir)

      assert Enum.map(Compare.all_pages(), & &1.slug) == ["live-page"]
      assert Compare.get("live-page").title =~ "Live Page"
      assert Compare.get("absent") == nil
    end

    test "maybe_hot_reload/0 recompiles when the tree changed and the flag is on" do
      # The stored stamp is this fixture dir's; the default (real) dir
      # differs, so the flagged call recompiles it. The env flag is
      # captured and restored on exit — deleting it unconditionally
      # would clobber a value set by a wider scope.
      flag = Application.fetch_env(:flux_vale, :compare_hot_reload)
      Application.put_env(:flux_vale, :compare_hot_reload, true)

      on_exit(fn ->
        case flag do
          {:ok, value} -> Application.put_env(:flux_vale, :compare_hot_reload, value)
          :error -> Application.delete_env(:flux_vale, :compare_hot_reload)
        end
      end)

      assert :ok = Compare.maybe_hot_reload()
      assert Enum.any?(Compare.all_pages(), &(&1.slug == "pikapods"))
    end

    test "maybe_hot_reload/0 is a no-op while the flag is unset" do
      pages_before = Compare.all_pages()

      assert :ok = Compare.maybe_hot_reload()

      # The complete page set is unchanged: a reload that wrongly
      # loaded the real tree would replace the whole set, not just
      # add a page to it.
      assert Compare.all_pages() == pages_before
    end

    test "reload detects a same-second, same-size edit through the content digest", %{dir: dir} do
      write_page!(dir, "pikapods")
      path = Path.join(dir, "pikapods.md")
      stat = File.stat!(path)
      :ok = Loader.load!(dir)

      # An equal-length edit with the mtime restored: size and mtime
      # match the stored stamp, so only the content digest can catch
      # it. The 1-arity targets this fixture dir (the zero-arity
      # wrapper always checks the real tree).
      source = File.read!(path)
      File.write!(path, break(source, "Both run", "Each run"))
      File.touch!(path, stat.mtime)

      assert :ok = Loader.reload_if_changed!(dir)

      page = Compare.get("pikapods")
      assert page.body_html =~ "Each run"
    end
  end
end
