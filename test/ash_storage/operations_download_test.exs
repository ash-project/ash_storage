defmodule AshStorage.OperationsDownloadTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [source: 1]

  alias AshStorage.Operations
  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: TestService

  defp create_post! do
    AshStorage.Test.Post
    |> Ash.Changeset.for_create(:create, %{title: "p"})
    |> Ash.create!()
  end

  defp attach!(data \\ "hello world") do
    {:ok, %{blob: blob}} =
      Operations.attach(create_post!(), :cover_image, data,
        filename: "f.txt",
        content_type: "text/plain"
      )

    blob
  end

  defp collect(enum), do: enum |> Enum.to_list() |> IO.iodata_to_binary()

  describe "download/2" do
    test "downloads and verifies when blob.checksum matches stored bytes" do
      blob = attach!()
      assert {:ok, "hello world"} = Operations.download(blob)
    end

    test "returns checksum_mismatch when stored bytes have been tampered with" do
      blob = attach!()
      TestService.upload(blob.key, source("tampered"), AshStorage.Service.Context.new([]))

      assert {:error,
              %AshStorage.Error.ChecksumMismatch{operation: :download, algorithm: :sha256}} =
               Operations.download(blob)
    end

    test "skips verification when blob.checksum is empty" do
      blob = attach!() |> Map.put(:checksum, "")
      assert {:ok, "hello world"} = Operations.download(blob)
    end

    test "skips verification when blob.checksum is nil" do
      blob = attach!() |> Map.put(:checksum, nil)
      assert {:ok, "hello world"} = Operations.download(blob)
    end

    test "propagates not_found from the service" do
      blob = attach!() |> Map.put(:key, "does/not/exist")

      assert {:error, %AshStorage.Error.NotFound{key: "does/not/exist"}} =
               Operations.download(blob)
    end
  end

  describe "stream_download_from_service/3" do
    test "falls back to download/2 for a service without stream_download/2" do
      ctx = Context.new([])
      key = "stream-fallback-#{System.unique_integer([:positive])}"

      {:ok, _} = TestService.upload(key, source("hello world"), ctx)

      refute Code.ensure_loaded?(TestService) and
               function_exported?(TestService, :stream_download, 2)

      assert {:ok, enum} = Operations.stream_download_from_service(TestService, ctx, key)
      assert collect(enum) == "hello world"
    end

    test "propagates errors from the fallback download/2" do
      ctx = Context.new([])

      assert {:error, %AshStorage.Error.NotFound{}} =
               Operations.stream_download_from_service(TestService, ctx, "missing")
    end

    test "yields no chunks for an empty body on the fallback path" do
      ctx = Context.new([])
      key = "stream-empty-#{System.unique_integer([:positive])}"

      {:ok, _} = TestService.upload(key, source(""), ctx)

      assert {:ok, enum} = Operations.stream_download_from_service(TestService, ctx, key)
      assert Enum.to_list(enum) == []
    end

    test "ignores a caller-supplied :expected_md5 on the fallback path" do
      ctx = Context.new([]) |> Context.put_expected_md5("not-the-real-md5")
      key = "stream-md5-#{System.unique_integer([:positive])}"

      {:ok, _} = TestService.upload(key, source("hello world"), ctx)

      assert {:ok, enum} = Operations.stream_download_from_service(TestService, ctx, key)
      assert collect(enum) == "hello world"
    end

    @tag :tmp_dir
    test "dispatches to the service implementation when it exists", %{tmp_dir: tmp_dir} do
      ctx = Context.new(root: tmp_dir, base_url: "/files")
      File.write!(Path.join(tmp_dir, "big.bin"), "streamed bytes")

      assert {:ok, stream} =
               Operations.stream_download_from_service(AshStorage.Service.Disk, ctx, "big.bin")

      assert %File.Stream{} = stream
      assert collect(stream) == "streamed bytes"
    end
  end

  describe "stream_download/2" do
    test "streams a blob's bytes" do
      blob = attach!()
      assert {:ok, enum} = Operations.stream_download(blob)
      assert collect(enum) == "hello world"
    end

    test "propagates not_found from the service" do
      blob = attach!() |> Map.put(:key, "does/not/exist")
      assert {:error, %AshStorage.Error.NotFound{}} = Operations.stream_download(blob)
    end

    test "does not checksum-verify, unlike download/2" do
      blob = attach!()
      TestService.upload(blob.key, source("tampered"), Context.new([]))

      assert {:error,
              %AshStorage.Error.ChecksumMismatch{operation: :download, algorithm: :sha256}} =
               Operations.download(blob)

      assert {:ok, enum} = Operations.stream_download(blob)
      assert collect(enum) == "tampered"
    end
  end
end
