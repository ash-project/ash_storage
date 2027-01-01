defmodule AshStorage.ImageDimensionsAnalyzerTest do
  use AshStorage.StorageCase, async: false

  alias AshStorage.Analyzers.ImageDimensions

  import AshStorage.Test.Helpers, only: [tmp_path: 1]

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [{"image_dimensions_post", AshStorage.ImageDimensionsAnalyzerTest.Post}]
  end

  defmodule Post do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:test)
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.ImageDimensionsAnalyzerTest.Storage.Attachment)

      has_one_attached :image do
        analyzer(AshStorage.Analyzers.ImageDimensions)
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]
    end
  end

  test "an attachment stores only the dimension summary in the named blob analysis" do
    post = Ash.create!(Post, %{})

    assert {:ok, %{blob: blob}} =
             AshStorage.Operations.attach(post, :image, png(2, 4),
               filename: "image.png",
               content_type: "image/png"
             )

    assert blob.analysis["image_dimensions"] == %{"height" => 4, "width" => 2, "format" => "png"}
    assert blob.ash_storage["analyzers"]["image_dimensions"]["status"] == "complete"
  end

  test "accepts the supported content types, skips other types" do
    for mime <- ~w(image/png image/jpeg image/jpg image/gif image/bmp image/x-ms-bmp) do
      assert ImageDimensions.accept?(mime)
    end

    for mime <- ~w(application/pdf image/svg+xml video/mp4 text/plain) do
      refute ImageDimensions.accept?(mime)
    end
  end

  test "returns dimensions and detected format, without embedded metadata" do
    binary = png(3, 5)
    path = write_file("no-misleading-extension.txt", binary)

    assert {:ok, %{"format" => "png", "width" => 3, "height" => 5} = result} =
             ImageDimensions.analyze(path, [])

    assert map_size(result) == 3
  end

  test "recognizes GIF and does not rely on its filename" do
    binary =
      <<"GIF89a", 1::little-16, 1::little-16, 0x80, 0, 0, 0, 0, 0, 255, 255, 255, 0x2C,
        0::size(32), 1::little-16, 1::little-16, 0, 2, 2, 0x44, 1, 0, 0x3B>>

    assert {:ok, %{"format" => "gif", "width" => 1, "height" => 1}} =
             ImageDimensions.analyze(write_file("gif-as-jpeg.jpg", binary), [])
  end

  test "recognizes an independently encoded JPEG and preserves the jpeg format label" do
    binary =
      Base.decode64!(
        "/9j/4AAQSkZJRgABAgAAAQABAAD//gAPTGF2YzYzLjEuMTAyAP/bAEMACAQEBAQEBQUFBQUFBgYGBgYGBgYGBgYGBgcHBwgICAcHBwYGBwcICAgICQkJCAgICAkJCgoKDAwLCw4ODhERFP/EAEsAAQEAAAAAAAAAAAAAAAAAAAAIAQEAAAAAAAAAAAAAAAAAAAAAEAEAAAAAAAAAAAAAAAAAAAAAEQEAAAAAAAAAAAAAAAAAAAAA/8AAEQgABgAIAwEiAAIRAAMRAP/aAAwDAQACEQMRAD8An8AH/9k="
      )

    assert {:ok, %{"format" => "jpeg", "width" => 8, "height" => 6}} =
             ImageDimensions.analyze(write_file("jpeg.jpg", binary), [])
  end

  test "reads dimensions of a valid bottom-up bitmap" do
    # 2 x 3 pixels, 24-bit rows padded to four-byte boundaries.
    pixels = :binary.copy(<<0>>, 24)

    binary =
      <<"BM", 78::little-32, 0::32, 54::little-32, 40::little-32, 2::little-32, 3::little-32,
        1::little-16, 24::little-16, 0::32, 24::little-32, 0::128, pixels::binary>>

    assert {:ok, %{"format" => "bmp", "width" => 2, "height" => 3}} =
             ImageDimensions.analyze(write_file("bitmap.bmp", binary), [])
  end

  test "unrecognized and malformed input returns analyzer errors" do
    assert {:error, :unsupported_format} =
             ImageDimensions.analyze(write_file("invalid.png", "not an image"), [])

    assert {:error, reason} =
             ImageDimensions.analyze(
               write_file("truncated.png", <<137, "PNG", 13, 10, 26, 10>>),
               []
             )

    assert reason in [:invalid_image, :dimensions_unavailable, :unsupported_format]
  end

  test "bounds the amount of data read and accepts files exactly at the limit" do
    binary = png(2, 4)
    path = write_file("bounded.png", binary)

    assert {:ok, _} = ImageDimensions.analyze(path, max_bytes: byte_size(binary))

    assert {:error, :file_too_large} =
             ImageDimensions.analyze(path, max_bytes: byte_size(binary) - 1)

    assert {:error, :invalid_max_bytes} = ImageDimensions.analyze(path, max_bytes: 0)
  end

  test "file errors do not raise" do
    assert {:error, :enoent} = ImageDimensions.analyze(tmp_path("missing.png"), [])

    assert {:error, :unsupported_format} =
             ImageDimensions.analyze(write_file("empty.png", <<>>), [])
  end

  defp write_file(name, binary) do
    path = tmp_path(name)
    File.write!(path, binary)
    path
  end

  defp png(width, height) do
    # Valid, all-black RGB image; no external fixture or image dependency.
    pixels = :binary.copy(<<0>> <> :binary.copy(<<0, 0, 0>>, width), height)

    <<137, "PNG", 13, 10, 26, 10>> <>
      chunk("IHDR", <<width::32, height::32, 8, 2, 0, 0, 0>>) <>
      chunk("tEXt", <<"Comment", 0, "not exposed">>) <>
      chunk("IDAT", :zlib.compress(pixels)) <>
      chunk("IEND", <<>>)
  end

  defp chunk(type, data) do
    value = type <> data
    <<byte_size(data)::32, value::binary, :erlang.crc32(value)::32>>
  end
end
