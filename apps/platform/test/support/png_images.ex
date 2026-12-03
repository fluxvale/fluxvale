defmodule TestSupport.PngImages do
  @moduledoc """
  PNG header reading for the content tests (#962): the og-images
  contract test, the seeded-screenshots pin, and the blog lint tests
  all assert a file is a PNG of an exact size. Parses the signature
  and the IHDR width/height straight from the bytes — no image
  dependency.
  """

  @signature <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>>

  @doc "True when the bytes carry the PNG signature."
  @spec png?(binary()) :: boolean()
  def png?(<<@signature, _::binary>>), do: true
  def png?(_bytes), do: false

  @doc """
  The IHDR `{width, height}` (bytes 16..24, big-endian), or `:corrupt`
  when the bytes are too short to carry it.
  """
  @spec dimensions(binary()) :: {pos_integer(), pos_integer()} | :corrupt
  def dimensions(bytes) when byte_size(bytes) >= 24 do
    <<_::binary-size(16), width::integer-size(32), height::integer-size(32), _::binary>> = bytes
    {width, height}
  end

  def dimensions(_bytes), do: :corrupt
end
