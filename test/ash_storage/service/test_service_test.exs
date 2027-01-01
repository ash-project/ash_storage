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

    test "names the declared type, size and checksum, and expires", %{ctx: ctx} do
      md5 = Base.encode64(:erlang.md5("hello"))

      assert {:ok, target} =
               TestService.direct_upload(
                 "named-key",
                 ctx,
                 request("hello", checksum: {:md5, md5})
               )

      assert target.headers == %{
               "content-type" => "text/plain",
               "content-length" => "5",
               "content-md5" => md5
             }

      assert target.checksum_algorithm == :md5
      assert DateTime.diff(target.expires_at, DateTime.utc_now()) in 899..900

      sha256 = Base.encode64(:crypto.hash(:sha256, "hello"))

      assert {:ok, %{headers: %{"x-checksum-sha256" => ^sha256}, checksum_algorithm: :sha256}} =
               TestService.direct_upload(
                 "named-key",
                 ctx,
                 request("hello", checksum: {:sha256, sha256})
               )
    end
  end

  describe "put_direct/2" do
    setup %{ctx: ctx} do
      key = "direct-#{System.unique_integer([:positive])}"
      %{key: key, prepare: &TestService.direct_upload(key, ctx, request("hello", &1))}
    end

    test "stores the declared body once", %{ctx: ctx, key: key, prepare: prepare} do
      md5 = Base.encode64(:erlang.md5("hello"))
      {:ok, target} = prepare.(checksum: {:md5, md5})

      assert TestService.put_direct(target, "hello") == :ok
      assert {:ok, "hello"} = read(TestService, key, ctx)
      assert {:ok, %{checksum: {:md5, ^md5}}} = TestService.head(key, ctx)

      assert TestService.put_direct(target, "hello") == {:error, :used}

      # once the file is deleted, the target takes an upload again
      :ok = TestService.delete(key, ctx)
      assert TestService.put_direct(target, "hello") == :ok
    end

    test "refuses another size, type or checksum, and stores nothing",
         %{ctx: ctx, key: key, prepare: prepare} do
      {:ok, target} = prepare.([])
      assert TestService.put_direct(target, "hello!") == {:error, :byte_size}
      assert TestService.put_direct(target, "") == {:error, :byte_size}

      other_type = %{target | headers: Map.put(target.headers, "content-type", "text/html")}
      assert TestService.put_direct(other_type, "hello") == {:error, :content_type}

      {:ok, target} = prepare.(checksum: {:md5, Base.encode64(:erlang.md5("hello"))})
      assert TestService.put_direct(target, "jello") == {:error, :checksum}

      {:ok, target} =
        prepare.(checksum: {:sha256, Base.encode64(:crypto.hash(:sha256, "hello"))})

      assert TestService.put_direct(target, "jello") == {:error, :checksum}

      refute TestService.exists?(key, name: @table)

      # a refused body leaves the target open
      assert TestService.put_direct(target, "hello") == :ok
      assert {:ok, "hello"} = read(TestService, key, ctx)
    end

    test "reports the SHA-256 of a file stored against a declared one",
         %{ctx: ctx, key: key, prepare: prepare} do
      sha256 = Base.encode64(:crypto.hash(:sha256, "hello"))
      {:ok, target} = prepare.(checksum: {:sha256, sha256})

      assert TestService.put_direct(target, "hello") == :ok
      assert {:ok, %{checksum: {:sha256, ^sha256}}} = TestService.head(key, ctx)

      # until the file is replaced through upload/3
      {:ok, _} = TestService.upload(key, source("hello"), ctx)
      assert {:ok, %{checksum: {:md5, _}}} = TestService.head(key, ctx)
    end

    test "refuses a body after the target expires", %{prepare: prepare} do
      {:ok, target} = prepare.(expires_in: 1)
      Process.sleep(1_100)

      assert TestService.put_direct(target, "hello") == {:error, :expired}
    end

    test "raises for a target it did not return" do
      target = %AshStorage.DirectUpload.Target{url: "http://test.local/elsewhere", method: :put}

      assert_raise ArgumentError, ~r/no direct upload/, fn ->
        TestService.put_direct(target, "hello")
      end
    end
  end

  defp request(body, opts) do
    struct!(
      %AshStorage.DirectUpload.Request{
        filename: "f.txt",
        content_type: "text/plain",
        byte_size: byte_size(body),
        expires_in: 900
      },
      opts
    )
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
