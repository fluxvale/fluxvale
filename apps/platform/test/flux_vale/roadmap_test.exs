defmodule FluxVale.RoadmapTest do
  @moduledoc """
  The roadmap loader (#980): a valid file publishes the frontmatter
  and the rendered body, `last_updated` parses as a Date, and a
  missing file or invalid frontmatter raises ArgumentError — the blog
  loader's stance (a bad page stops the boot, never serves
  half-parsed).
  """

  use ExUnit.Case, async: false

  alias FluxVale.Roadmap

  # load! publishes to :persistent_term (global state) — every test
  # restores the boot-published copy on exit, and the suite runs
  # unbuffered for the same reason the blog/docs fixture tests do.
  setup context do
    # The test atom carries slashes and spaces (describe/test names) —
    # flatten it into one safe path segment. Pid + unique integer in
    # the name: two concurrent local mix test runs must not share one
    # fixture file (MIX_TEST_PARTITION isolates only the database, the
    # #241 stance).
    safe =
      context.test
      |> Atom.to_string()
      |> String.replace(~r/[^a-zA-Z0-9]+/, "-")

    path =
      Path.join(
        System.tmp_dir!(),
        "roadmap-test-#{:os.getpid()}-#{System.unique_integer([:positive])}-#{safe}.md"
      )

    on_exit(fn ->
      File.rm(path)
      Roadmap.load!()
    end)

    %{path: path}
  end

  defp write_page!(path, frontmatter, body) do
    File.write!(path, "---\n#{frontmatter}\n---\n\n#{body}")
  end

  @valid_frontmatter """
  title: Roadmap
  description: What FluxVale is building next.
  last_updated: 2026-12-04
  """

  test "load! publishes the frontmatter and the rendered body", %{path: path} do
    write_page!(path, @valid_frontmatter, "## Shipping next\n\n- One item.\n")

    assert :ok = Roadmap.load!(path)

    page = Roadmap.loaded()
    assert page.title == "Roadmap"
    assert page.description == "What FluxVale is building next."
    assert page.body_html =~ "<h2"
    assert page.body_html =~ "Shipping next"
    assert page.body_html =~ "One item."
  end

  test "last_updated parses as a Date", %{path: path} do
    write_page!(path, @valid_frontmatter, "body")

    assert :ok = Roadmap.load!(path)
    assert Roadmap.last_updated() == ~D[2026-12-04]
  end

  test "load! raises on a missing file", %{path: path} do
    assert_raise ArgumentError, ~r/roadmap content missing.*#{path}/s, fn ->
      Roadmap.load!(path)
    end
  end

  test "load! raises on a file without frontmatter", %{path: path} do
    File.write!(path, "just a body, no frontmatter block\n")

    assert_raise ArgumentError, ~r/roadmap content invalid.*missing frontmatter/s, fn ->
      Roadmap.load!(path)
    end
  end

  test "load! raises on missing frontmatter fields", %{path: path} do
    write_page!(path, "title: Roadmap\nlast_updated: 2026-12-04", "body")

    assert_raise ArgumentError, ~r/roadmap frontmatter missing description/s, fn ->
      Roadmap.load!(path)
    end
  end

  test "load! raises on a non-string title", %{path: path} do
    write_page!(path, "title: 42\ndescription: d\nlast_updated: 2026-12-04", "body")

    assert_raise ArgumentError, ~r/roadmap frontmatter title must be a string.*42/s, fn ->
      Roadmap.load!(path)
    end
  end

  test "load! raises on a last_updated that is not an ISO date", %{path: path} do
    write_page!(path, "title: Roadmap\ndescription: d\nlast_updated: not-a-date", "body")

    assert_raise ArgumentError, ~r/roadmap frontmatter last_updated must be an ISO date/s, fn ->
      Roadmap.load!(path)
    end
  end

  # A YAML value that is not a string at all (2026 parses as an
  # integer) takes the same loud exit.
  test "load! raises on a non-string last_updated", %{path: path} do
    write_page!(path, "title: Roadmap\ndescription: d\nlast_updated: 2026", "body")

    assert_raise ArgumentError,
                 ~r/roadmap frontmatter last_updated must be an ISO date.*2026/s,
                 fn ->
                   Roadmap.load!(path)
                 end
  end

  test "load! raises on a missing last_updated", %{path: path} do
    write_page!(path, "title: Roadmap\ndescription: d", "body")

    assert_raise ArgumentError, ~r/roadmap frontmatter missing last_updated/s, fn ->
      Roadmap.load!(path)
    end
  end

  describe "reload_if_changed!/1" do
    test "a clean file is a no-op, an edit reloads", %{path: path} do
      write_page!(path, @valid_frontmatter, "## Before\n")
      assert :ok = Roadmap.load!(path)
      assert Roadmap.loaded().body_html =~ "Before"

      assert :ok = Roadmap.reload_if_changed!(path)
      assert Roadmap.loaded().body_html =~ "Before"

      write_page!(path, @valid_frontmatter, "## After\n")
      assert :ok = Roadmap.reload_if_changed!(path)
      assert Roadmap.loaded().body_html =~ "After"
    end
  end

  describe "maybe_hot_reload/0" do
    test "recompiles when the file changed and the flag is on" do
      # The stored stamp is the fixture file's; the default (real)
      # synced copy differs, so the flagged call recompiles it. The
      # env flag is restored on exit — leaking it would flip the
      # no-op test below (the blog loader test's pattern).
      Application.put_env(:flux_vale, :roadmap_hot_reload, true)
      on_exit(fn -> Application.delete_env(:flux_vale, :roadmap_hot_reload) end)

      assert :ok = Roadmap.maybe_hot_reload()
      assert Roadmap.loaded().title == "Roadmap"
    end

    test "is a no-op while the flag is unset" do
      assert :ok = Roadmap.maybe_hot_reload()
    end
  end
end
