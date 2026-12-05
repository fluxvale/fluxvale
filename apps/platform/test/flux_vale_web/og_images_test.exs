defmodule FluxValeWeb.OgImagesTest do
  @moduledoc """
  The og-images contract test (#962): every declared card path ships as
  a real file, is a PNG of the card geometry (1200x630, the constants
  in `FluxValeWeb.OgImages`), stays within the byte limit, and the
  `images/og/` directory holds exactly the declared family — a card
  without a page, or a page without a card, fails here. The head's
  width/height/alt values themselves are pinned by the controller
  tests.
  """

  use ExUnit.Case, async: true

  import TestSupport.PngImages

  alias FluxVale.Docs.Sections
  alias FluxValeWeb.AgentDocsController
  alias FluxValeWeb.BlogController
  alias FluxValeWeb.CatalogController
  alias FluxValeWeb.CompareController
  alias FluxValeWeb.DocsController
  alias FluxValeWeb.OgImages
  alias FluxValeWeb.PageController
  alias FluxValeWeb.PolicyController
  alias FluxValeWeb.PricingController

  @static_root Application.app_dir(:flux_vale, "priv/static")
  @og_dir Path.join(@static_root, "images/og")

  # Every card path, read from the declarations — no retyped literals.
  defp declared_paths do
    pages = [
      PageController.og_image(),
      PricingController.og_image(),
      CatalogController.og_image(),
      BlogController.og_image(),
      DocsController.og_image(),
      AgentDocsController.og_image(),
      CompareController.og_image()
    ]

    policy_og_images = PolicyController.og_images()
    policies = Enum.map(policy_og_images, fn {_key, path} -> path end)
    section_maps = Sections.sections()
    sections = Enum.map(section_maps, & &1.og_image)

    Enum.sort(pages ++ policies ++ sections)
  end

  test "the declarations cover the full family exactly once" do
    paths = declared_paths()

    assert length(paths) == 16
    assert Enum.uniq(paths) == paths
  end

  test "every declared card is a 1200x630 PNG within the byte limit" do
    static_root = Application.app_dir(:flux_vale, "priv/static")

    for path <- declared_paths() do
      relative = String.trim_leading(path, "/")
      expanded = Path.expand(relative, static_root)

      assert File.exists?(expanded), "#{path} does not ship under priv/static"

      bytes = File.read!(expanded)
      assert png?(bytes), "#{path} is not a PNG"

      assert dimensions(bytes) == {OgImages.card_width(), OgImages.card_height()},
             "#{path} is not a #{OgImages.card_width()}x#{OgImages.card_height()} PNG"

      assert byte_size(bytes) <= OgImages.max_bytes(), "#{path} exceeds the byte limit"
    end
  end

  test "the og directory holds exactly the declared cards" do
    pattern = Path.join(@og_dir, "*.png")

    shipped =
      pattern
      |> Path.wildcard()
      |> Enum.map(&Path.basename/1)
      |> Enum.sort()

    assert shipped == Enum.map(declared_paths(), &Path.basename/1)
  end

  test "the default image follows the card rule too" do
    default_path = Application.app_dir(:flux_vale, "priv/static/images/og-default.png")
    bytes = File.read!(default_path)

    assert png?(bytes)
    assert dimensions(bytes) == {OgImages.card_width(), OgImages.card_height()}
    assert byte_size(bytes) <= OgImages.max_bytes()
  end
end
