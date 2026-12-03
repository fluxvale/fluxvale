defmodule FluxVale.Seeds.CatalogScreenshotsTest do
  @moduledoc """
  #611 S1's CI gate (plan §4.3): every seeded `screenshots.src` must
  resolve to a shipped static file under `priv/static`, and (#962) be a
  PNG of the share-card geometry the head declares (1440x900, the
  constants in `FluxValeWeb.OgImages`).
  """

  use ExUnit.Case, async: true

  import TestSupport.PngImages

  alias FluxVale.Seeds.CatalogData
  alias FluxValeWeb.OgImages

  test "every seeded screenshots.src resolves to a shipped static file" do
    static_root = Application.app_dir(:flux_vale, "priv/static")

    srcs = screenshot_srcs(CatalogData.entries())

    # Vacuous until S7: with no seeded screenshots this loops zero
    # times, and each S7 capture makes it assert one more file.
    for src <- srcs do
      # src is app-absolute; expand relative to the static root (the
      # blog lint's og_image stance). The type rejects `..` segments
      # outright now (hostile review #326's hygiene class), so this
      # containment check is belt to that braces — kept because the
      # file-existence assertion needs the expanded path anyway.
      relative = String.trim_leading(src, "/")
      expanded = Path.expand(relative, static_root)

      assert String.starts_with?(expanded, Path.expand(static_root)),
             "#{src} must resolve inside the static root"

      assert File.exists?(expanded), "#{src} does not resolve to a shipped static file"
    end
  end

  # #962: the app pages' og:image:width/height are constants (the
  # controller's module attributes), so the served files must actually
  # be that shape — a re-captured screenshot of any other size fails
  # here, not in the launch audit.
  test "every seeded screenshot is a PNG of 1440x900" do
    static_root = Application.app_dir(:flux_vale, "priv/static")

    for src <- screenshot_srcs(CatalogData.entries()) do
      relative = String.trim_leading(src, "/")
      expanded = Path.expand(relative, static_root)
      bytes = File.read!(expanded)

      assert png?(bytes), "#{src} is not a PNG"

      assert dimensions(bytes) == {OgImages.screenshot_width(), OgImages.screenshot_height()},
             "#{src} is not a #{OgImages.screenshot_width()}x#{OgImages.screenshot_height()} PNG"
    end
  end

  defp screenshot_srcs(entries) do
    for entry <- entries,
        app <- entry.apps,
        screenshot <- app.screenshots,
        do: screenshot["src"]
  end
end
