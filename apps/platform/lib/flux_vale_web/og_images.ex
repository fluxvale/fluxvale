defmodule FluxValeWeb.OgImages do
  @moduledoc """
  The OG image rule, one place (#962): generated cards and the default
  are exactly 1200x630 PNG at most 300 KB, catalog screenshots are
  1440x900 PNG. The head's og:image:width/height come from these
  constants — pinned by tests, never read from disk at request time.
  The launch audit checks the served file against the declared numbers.
  """

  @card_width 1200
  @card_height 630
  @max_bytes 307_200
  @screenshot_width 1440
  @screenshot_height 900

  @doc "The generated cards' width — also the default image's."
  @spec card_width() :: pos_integer()
  def card_width, do: @card_width

  @doc "The generated cards' height — also the default image's."
  @spec card_height() :: pos_integer()
  def card_height, do: @card_height

  @doc "The largest a card or post OG image may be: 300 KB."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "The catalog screenshots' width."
  @spec screenshot_width() :: pos_integer()
  def screenshot_width, do: @screenshot_width

  @doc "The catalog screenshots' height."
  @spec screenshot_height() :: pos_integer()
  def screenshot_height, do: @screenshot_height
end
