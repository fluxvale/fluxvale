defmodule Mix.Tasks.Compare.LintTest do
  @moduledoc false

  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  import TestSupport.CompareFixtures

  alias Mix.Tasks.Compare.Lint

  describe "run/1" do
    test "valid content reports ok against the shipped directory" do
      assert capture_io(fn -> Lint.run([]) end) =~ "compare content ok"
    end

    test "invalid content prints every error and exits non-zero" do
      dir = page_dir(:task_fail)
      write_source!(dir, "broken.md", "---\ntitle: Broken\n---\n\nBody\n")

      # Mix.Shell.IO.error writes to :stderr — capture it, not stdio.
      output =
        capture_io(:stderr, fn ->
          assert catch_exit(Lint.run([dir])) == {:shutdown, 1}
        end)

      assert output =~ "broken.md"
      assert output =~ ~s(missing required field "description")
      assert output =~ "mix compare.lint failed"
    end
  end
end
