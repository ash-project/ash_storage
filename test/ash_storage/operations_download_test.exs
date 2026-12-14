defmodule AshStorage.OperationsDownloadTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [source: 1]

  alias AshStorage.Operations
  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: TestService

  defmodule Unasked do
    @moduledoc false
    # Grants :range, and fails the test if it is asked to read
    use AshStorage.Test.StubService

    @impl true
    def capabilities(_ctx), do: [:range]

    @impl true
    def stream(_key, _ctx, opts), do: raise("stream/3 was called with #{inspect(opts)}")
  end

  defmodule NoRange do
    @moduledoc false
    # Grants nothing, and fails the test if it is asked to read
    use AshStorage.Test.StubService

    @impl true
    def stream(_key, _ctx, opts), do: raise("stream/3 was called with #{inspect(opts)}")
  end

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

    test "reads a range" do
      blob = attach!()

      assert {:ok, enum} = Operations.stream_download(blob, range: {6, nil})
      assert collect(enum) == "world"

      assert {:ok, enum} = Operations.stream_download(blob, range: {0, 4})
      assert collect(enum) == "hello"
    end

    test "with a range that is not {first, last} in order raises before the service is called" do
      blob = attach!()
      ctx = Context.new([])

      for range <- [{-1, 3}, 5, {5, 2}, {nil, 3}, {0, -1}] do
        assert_raise ArgumentError, ~r/^invalid :range #{Regex.escape(inspect(range))}\./, fn ->
          Operations.stream_download(blob, range: range)
        end

        # a service that would answer is not asked
        assert_raise ArgumentError, ~r/invalid :range/, fn ->
          AshStorage.Pipeline.Service.stream(Unasked, blob.key, ctx, range: range)
        end
      end

      assert {:ok, enum} = Operations.stream_download(blob, range: {0, 0})
      assert collect(enum) == "h"
    end

    test "with a range is Unsupported for a service that does not grant :range" do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: {NoRange, []}]
      )

      on_exit(fn -> Application.delete_env(:ash_storage, AshStorage.Test.Blob) end)
      blob = attach!() |> Map.put(:service_name, "configurable")

      assert {:error,
              %AshStorage.Error.Unsupported{
                operation: :stream,
                capability: :range,
                service: :configurable
              }} = Operations.stream_download(blob, range: {0, 4})
    end
  end

  describe "a read that fails in the middle" do
    defmodule FailsMidway do
      @moduledoc false
      use AshStorage.Test.StubService

      @impl true
      def stream(key, _ctx, _opts) do
        {:ok,
         Stream.map([1, 2], fn
           1 -> "first bytes"
           2 -> raise %AshStorage.Error.Unavailable{operation: :stream, key: key, reason: :closed}
         end)}
      end
    end

    test "comes back from download/2 as an error" do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: {FailsMidway, []}]
      )

      on_exit(fn -> Application.delete_env(:ash_storage, AshStorage.Test.Blob) end)
      blob = attach!() |> Map.put(:service_name, "configurable") |> Map.put(:checksum, nil)

      assert {:error, %AshStorage.Error.Unavailable{reason: :closed}} = Operations.download(blob)
    end
  end
end
