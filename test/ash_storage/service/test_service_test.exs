defmodule AshStorage.Service.TestServiceTest do
  use ExUnit.Case, async: true

  import AshStorage.Test.Helpers,
    only: [source: 1, mismatched_source: 1, read: 3, url!: 3, url!: 4]

  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: TestService

  # Use a unique table name per test module to allow async
  @table :"#{__MODULE__}"

  setup do
    TestService.start(name: @table)
    TestService.reset!(name: @table)
    ctx = Context.new(name: @table)
    {:ok, ctx: ctx}
  end

  describe "upload/3 and download/2" do
    test "stores and retrieves binary data", %{ctx: ctx} do
      assert {:ok, %{}} = TestService.upload("file.txt", source("hello"), ctx)
      assert {:ok, "hello"} = read(TestService, "file.txt", ctx)
    end

    test "stores and retrieves iolist data", %{ctx: ctx} do
      assert {:ok, %{}} = TestService.upload("file.txt", source(["hello", " ", "world"]), ctx)
      assert {:ok, "hello world"} = read(TestService, "file.txt", ctx)
    end

    test "returns not_found for missing key", %{ctx: ctx} do
      assert {:error, %AshStorage.Error.NotFound{operation: :stream, key: "missing"}} =
               read(TestService, "missing", ctx)
    end

    test "overwrites existing key", %{ctx: ctx} do
      TestService.upload("key", source("first"), ctx)
      TestService.upload("key", source("second"), ctx)
      assert {:ok, "second"} = read(TestService, "key", ctx)
    end

    test "refuses a source whose checksum does not match, and keeps the file the key held",
         %{ctx: ctx} do
      TestService.upload("key", source("first"), ctx)

      assert {:error,
              %AshStorage.Error.ChecksumMismatch{
                operation: :upload,
                key: "key",
                algorithm: :sha256
              }} = TestService.upload("key", mismatched_source("second"), ctx)

      assert {:ok, "first"} = read(TestService, "key", ctx)
    end
  end

  describe "head/2" do
    test "reports the size and the MD5, as S3 does for a direct upload", %{ctx: ctx} do
      TestService.upload("key", source("hello"), ctx)
      md5 = Base.encode64(:crypto.hash(:md5, "hello"))

      assert {:ok, %{byte_size: 5, checksum: {:md5, ^md5}, content_type: nil}} =
               TestService.head("key", ctx)
    end
  end

  describe "delete/2" do
    test "removes a stored file", %{ctx: ctx} do
      TestService.upload("file.txt", source("data"), ctx)
      assert :ok = TestService.delete("file.txt", ctx)
      assert {:error, %AshStorage.Error.NotFound{}} = read(TestService, "file.txt", ctx)
    end

    test "succeeds for missing key", %{ctx: ctx} do
      assert :ok = TestService.delete("missing", ctx)
    end
  end

  describe "list_keys/1" do
    test "returns all stored keys" do
      opts = [name: @table]
      TestService.upload("a.txt", source("1"), Context.new(opts))
      TestService.upload("b.txt", source("2"), Context.new(opts))
      TestService.upload("c.txt", source("3"), Context.new(opts))

      keys = TestService.list_keys(opts)
      assert Enum.sort(keys) == ["a.txt", "b.txt", "c.txt"]
    end

    test "returns empty list when nothing stored" do
      assert TestService.list_keys(name: @table) == []
    end
  end

  describe "reset!/1" do
    test "clears all stored files", %{ctx: ctx} do
      TestService.upload("a.txt", source("1"), ctx)
      TestService.upload("b.txt", source("2"), ctx)
      TestService.reset!(name: @table)

      assert TestService.list_keys(name: @table) == []
    end
  end

  describe "url/3" do
    test "generates a URL with default base", %{ctx: ctx} do
      assert url!(TestService, "my-key", ctx) == "http://test.local/storage/my-key"
    end

    test "generates a URL with custom base_url" do
      ctx = Context.new(name: @table, base_url: "http://cdn.example.com")
      assert url!(TestService, "my-key", ctx) == "http://cdn.example.com/my-key"
    end

    test "reports a disposition, the filename and the content type in the query", %{ctx: ctx} do
      assert url!(TestService, "my-key", ctx,
               disposition: :attachment,
               filename: "a b.png",
               content_type: "image/png"
             ) ==
               "http://test.local/storage/my-key?disposition=attachment&filename=a+b.png&content_type=image%2Fpng"

      assert url!(TestService, "my-key", ctx, filename: "a.png") ==
               "http://test.local/storage/my-key"
    end
  end

  describe "direct_upload/3" do
    test "generates upload URL and headers", %{ctx: ctx} do
      assert {:ok,
              %AshStorage.DirectUpload.Target{
                url: url,
                method: :put,
                headers: headers,
                expires_at: nil,
                checksum_algorithm: nil
              }} = TestService.direct_upload("my-key", ctx, %AshStorage.DirectUpload.Request{})

      assert url == "http://test.local/storage/direct/my-key"
      assert headers["content-type"] == "application/octet-stream"
    end

    test "uses provided content_type" do
      ctx = Context.new(name: @table, content_type: "image/png")

      assert {:ok, %{headers: headers}} =
               TestService.direct_upload("my-key", ctx, %AshStorage.DirectUpload.Request{})

      assert headers["content-type"] == "image/png"
    end
  end

  describe "round-trip" do
    test "binary data survives round-trip", %{ctx: ctx} do
      content = :crypto.strong_rand_bytes(1024)
      assert {:ok, %{}} = TestService.upload("random", source(content), ctx)
      assert {:ok, ^content} = read(TestService, "random", ctx)
    end
  end

  describe "auto-start" do
    test "auto-creates table on first upload" do
      table = :"auto_start_#{System.unique_integer([:positive])}"
      ctx = Context.new(name: table)

      # Don't call start — should auto-create
      assert {:ok, %{}} = TestService.upload("key", source("data"), ctx)
      assert {:ok, "data"} = read(TestService, "key", ctx)

      :ets.delete(table)
    end
  end

  describe "convenience helpers" do
    test "exists?/2 works with keyword opts", %{ctx: ctx} do
      TestService.upload("file.txt", source("data"), ctx)
      assert TestService.exists?("file.txt", name: @table)
    end

    test "download/2 works with keyword opts", %{ctx: ctx} do
      TestService.upload("file.txt", source("data"), ctx)
      assert {:ok, "data"} = TestService.download("file.txt", name: @table)
    end
  end
end
