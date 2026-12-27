defmodule Stateagent.Browser.ImageEvidence do
  @moduledoc "Server-side screenshot signature and dimension verification."

  @png_signature <<137, 80, 78, 71, 13, 10, 26, 10>>

  def inspect(
        <<@png_signature, 13::32, "IHDR", width::32, height::32, _bit_depth, _color_type,
          _compression, _filter, _interlace, _crc::32, _rest::binary>>
      )
      when width in 1..100_000 and height in 1..100_000,
      do: {:ok, "image/png", width, height}

  def inspect(<<0xFF, 0xD8, rest::binary>>), do: jpeg_dimensions(rest)
  def inspect(_), do: {:error, "malformed_message"}

  defp jpeg_dimensions(<<0xFF, marker, rest::binary>>) when marker in [0xD8, 0xD9],
    do: jpeg_dimensions(rest)

  defp jpeg_dimensions(<<0xFF, marker, length::16, data::binary-size(length - 2), rest::binary>>)
       when length >= 2 do
    if marker in [0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF] do
      case data do
        <<_precision, height::16, width::16, _::binary>>
        when width in 1..100_000 and height in 1..100_000 ->
          {:ok, "image/jpeg", width, height}

        _ ->
          {:error, "malformed_message"}
      end
    else
      jpeg_dimensions(rest)
    end
  end

  defp jpeg_dimensions(<<_byte, rest::binary>>), do: jpeg_dimensions(rest)
  defp jpeg_dimensions(_), do: {:error, "malformed_message"}
end
