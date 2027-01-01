if Code.ensure_loaded?(FormatParser) do
  defmodule AshStorage.Analyzers.ImageDimensions do
    @moduledoc """
    Extracts image dimensions using the optional `format_parser` dependency.

    Supports PNG, JPEG, GIF and BMP without decoding pixels or requiring a
    native image library. Add `{:format_parser, "~> 2.14"}` to your application's
    dependencies and register this analyzer on an attachment.

    Only the detected format and dimensions are stored in the blob's public
    analysis, not embedded metadata (which may contain private information).
    This is metadata inspection, not image validation or a security check.

    The default maximum file size is 20 MiB. Override it with the
    `:max_bytes` analyzer option.
    """

    @behaviour AshStorage.Analyzer

    @default_max_bytes 20 * 1024 * 1024
    @content_types ~w(image/png image/jpeg image/jpg image/gif image/bmp image/x-ms-bmp)
    @formats [:png, :jpg, :gif, :bmp]

    @impl true
    def accept?(content_type), do: content_type in @content_types

    @impl true
    def analyze(path, opts) do
      max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)

      with true <- is_integer(max_bytes) and max_bytes > 0,
           {:ok, data} <- read_bounded(path, max_bytes) do
        dimensions(data)
      else
        false -> {:error, :invalid_max_bytes}
        {:error, _} = error -> error
      end
    end

    defp read_bounded(path, max_bytes) do
      case File.open(path, [:read, :binary], &IO.binread(&1, max_bytes + 1)) do
        {:ok, data} when is_binary(data) and byte_size(data) <= max_bytes -> {:ok, data}
        {:ok, data} when is_binary(data) -> {:error, :file_too_large}
        {:ok, :eof} -> {:error, :unsupported_format}
        {:ok, {:error, _} = error} -> error
        {:error, _} = error -> error
      end
    end

    defp dimensions(data) do
      case FormatParser.Image.parse(data) do
        %FormatParser.Image{format: format, width_px: width, height_px: height}
        when format in @formats and is_integer(width) and width > 0 and is_integer(height) and
               height > 0 and width <= 0x7FFFFFFF and height <= 0x7FFFFFFF ->
          {:ok, %{"format" => format_name(format), "width" => width, "height" => height}}

        %FormatParser.Image{format: format} when format in @formats ->
          {:error, :dimensions_unavailable}

        _ ->
          {:error, :unsupported_format}
      end
    rescue
      # In particular, older parser releases can raise on malformed headers.
      # An invalid upload must report an analysis error, not fail the attachment.
      _ -> {:error, :invalid_image}
    end

    defp format_name(:jpg), do: "jpeg"
    defp format_name(format), do: Atom.to_string(format)
  end
end
