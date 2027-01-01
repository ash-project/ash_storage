defmodule AshStorage.Service.DiskTest do
  use ExUnit.Case, async: true

  import AshStorage.Test.CompileError, only: [compile_services: 2, validate_services: 2]

  import AshStorage.Test.Helpers,
    only: [source: 1, mismatched_source: 1, read: 3, url!: 3, url!: 4]

  alias AshStorage.Error
  alias AshStorage.Service.Context
  alias AshStorage.Service.Disk

  @moduletag :tmp_dir

  @secret "test-secret-32bytes!!!!!!!!!!!!!!"

  setup %{tmp_dir: tmp_dir} do
    ctx = Context.new(root: tmp_dir, base_url: "http://localhost:4000/storage")
    {:ok, ctx: ctx, root: tmp_dir}
  end

  describe "two Disk services of one blob resource" do
    defp problems(services) do
      definitions =
        for {name, opts} <- services, into: %{test: {AshStorage.Service.Test, root: "/srv/a"}} do
          {name, {Disk, opts}}
        end

      for {name, opts} <- services,
          {:error, messages} <- [
            Disk.validate_options(Context.new(opts, service: name), definitions)
          ],
          message <- messages do
        refute message =~ "srv"
        {name, message}
      end
    end

    test "on one root are refused, however it is written" do
      for {a, b} <- [
            {"/srv/a", "/srv/a"},
            {"/srv/a", "/srv/a/"},
            {"/srv/a", "/srv/b/../a"},
            {"files", Path.expand("files")}
          ] do
        assert [{:two, "has the same `:root` as" <> _}] = problems(one: [root: a], two: [root: b])
      end
    end

    test "on nested roots are refused, at the inner one" do
      assert [{:one, "has a `:root` inside the one of" <> _}] =
               problems(one: [root: "/srv/a/b"], two: [root: "/srv/a"])

      assert [{:two, "has a `:root` inside the one of" <> _}] =
               problems(one: [root: "/"], two: [root: "/srv/a"])
    end

    test "on different roots pass" do
      assert problems(one: [root: "/srv/a"], two: [root: "/srv/ab"], three: [root: "/srv/b"]) ==
               []
    end

    test "with a root that is missing or can come from the tenant pass" do
      tenant_opts = {__MODULE__, :none, []}

      assert problems(
               one: [root: "/srv/a"],
               two: [root: "/srv/a", tenant_opts: tenant_opts],
               three: [tenant_opts: tenant_opts],
               four: []
             ) == []
    end

    test "are reported when the resource compiles, and by validate!/1" do
      module = Module.concat(__MODULE__, SharedRoot)
      message = ":two has the same `:root` as :one"

      {in_section, output} =
        compile_services(module, """
        service :one, {AshStorage.Service.Disk, root: "/srv/a"}
        service :two, {AshStorage.Service.Disk, root: "/srv/a"}
        """)

      assert in_section =~ message
      assert output =~ message

      assert validate_services(module, []) =~ "#{inspect(module)}: #{message}"
      assert validate_services(module, two: {Disk, root: "/srv/b"}) == :ok
    end
  end

  describe "a service still defined with :secret" do
    @message "sets `:secret`, which AshStorage.Service.Disk no longer reads"

    test "is refused by the compiler and by validate!/1, which reads no capabilities then" do
      module = Module.concat(__MODULE__, OldSecret)

      {in_section, output} =
        compile_services(module, """
        service :old, {AshStorage.Service.Disk, root: "/srv/a", base_url: "/a", secret: "s3cr3t"}
        service :copies, {AshStorage.Service.Mirror, primary: :old, mirrors: [:other]}
        service :other, {AshStorage.Service.Disk, root: "/srv/b"}
        """)

      assert in_section =~ ":old " <> @message
      assert output =~ @message

      # a Mirror asks its children for their capabilities
      message = validate_services(module, [])
      assert message =~ "#{inspect(module)}: :old " <> @message
      assert message |> String.split("\n  * ") |> length() == 2

      for text <- [in_section, output, message], do: refute(text =~ "s3cr3t")

      assert validate_services(module, old: {Disk, root: "/srv/a", url_secret: "s3cr3t"}) == :ok
    end

    test "raises where it is used, instead of giving unsigned URLs", %{root: root} do
      ctx =
        Context.new([root: root, base_url: "/s", upload_url: "/u", secret: @secret],
          service: :old
        )

      for call <- [
            fn -> Disk.capabilities(ctx) end,
            fn -> Disk.url("k", ctx, %AshStorage.Service.UrlOptions{}) end,
            fn ->
              Disk.direct_upload("k", ctx, %AshStorage.DirectUpload.Request{byte_size: 5})
            end
          ] do
        error = assert_raise ArgumentError, call
        assert Exception.message(error) =~ "the service :old " <> @message
        refute Exception.message(error) =~ @secret
      end
    end
  end

  describe "the two secrets" do
    test "with :upload_secret only: direct uploads, and unsigned URLs", %{root: root} do
      ctx =
        Context.new(root: root, base_url: "/s", upload_url: "/u", upload_secret: @secret)

      assert Disk.capabilities(ctx) == [:direct_upload, :logical_checksum, :range, :url]
      assert url!(Disk, "k", ctx) == "/s/k"

      assert {:ok, %{url: "/u/k?token=" <> token}} =
               Disk.direct_upload("k", ctx, %AshStorage.DirectUpload.Request{byte_size: 5})

      assert {:ok, _} = AshStorage.Token.verify(token, @secret, purpose: :upload)
    end

    test "with :url_secret only: signed URLs, and no direct uploads", %{root: root} do
      ctx = Context.new(root: root, base_url: "/s", upload_url: "/u", url_secret: @secret)

      assert Disk.capabilities(ctx) == [:logical_checksum, :range, :url, :url_disposition]
      assert "/s/k?token=" <> _ = url!(Disk, "k", ctx)

      assert {:error, %Error.Unsupported{capability: :direct_upload}} =
               Disk.direct_upload("k", ctx, %AshStorage.DirectUpload.Request{byte_size: 5})
    end

    test "each signs what it is for", %{root: root} do
      ctx =
        Context.new(
          root: root,
          base_url: "/s",
          upload_url: "/u",
          url_secret: "the-url-secret",
          upload_secret: "the-upload-secret"
        )

      "/s/k?token=" <> token = url!(Disk, "k", ctx)
      assert {:ok, _} = AshStorage.Token.verify(token, "the-url-secret", purpose: :download)

      {:ok, %{url: "/u/k?token=" <> token}} =
        Disk.direct_upload("k", ctx, %AshStorage.DirectUpload.Request{byte_size: 5})

      assert {:ok, _} = AshStorage.Token.verify(token, "the-upload-secret", purpose: :upload)
    end
  end

  describe "upload/3" do
    test "uploads binary data", %{ctx: ctx, root: root} do
      assert {:ok, %{}} = Disk.upload("test.txt", source("hello world"), ctx)
      assert File.read!(Path.join(root, "test.txt")) == "hello world"
    end

    test "uploads iolist data", %{ctx: ctx, root: root} do
      assert {:ok, %{}} = Disk.upload("test.txt", source(["hello", " ", "world"]), ctx)
      assert File.read!(Path.join(root, "test.txt")) == "hello world"
    end

    test "writes a source of several chunks", %{ctx: ctx, root: root} do
      data = :binary.copy("0123456789abcdef", 16_384)

      assert {:ok, %{}} = Disk.upload("dest.txt", source(data), ctx)
      assert File.read!(Path.join(root, "dest.txt")) == data
    end

    test "creates nested directories as needed", %{ctx: ctx, root: root} do
      assert {:ok, %{}} = Disk.upload("a/b/c/test.txt", source("nested"), ctx)
      assert File.read!(Path.join(root, "a/b/c/test.txt")) == "nested"
    end
  end

  # POSIX modes; on Windows `File.chmod/2` only toggles the read-only flag.
  if match?({:unix, _}, :os.type()) do
    describe "file modes" do
      import Bitwise

      defp mode(path), do: File.stat!(path).mode &&& 0o777

      test "a new file is readable and writable by its owner only", %{ctx: ctx, root: root} do
        assert {:ok, %{}} = Disk.upload("test.txt", source("hello"), ctx)
        assert mode(Path.join(root, "test.txt")) == 0o600
      end

      test "a small and a large file get the same mode", %{ctx: ctx, root: root} do
        large = :binary.copy("x", 200_000)

        assert {:ok, %{}} = Disk.upload("small.txt", source(["a", "b"]), ctx)
        assert {:ok, %{}} = Disk.upload("large.txt", source(large), ctx)

        assert mode(Path.join(root, "small.txt")) == 0o600
        assert mode(Path.join(root, "large.txt")) == 0o600
        assert File.read!(Path.join(root, "large.txt")) == large
      end

      test "directories it creates are owner-only, existing ones are left alone", %{
        ctx: ctx,
        root: root
      } do
        File.mkdir!(Path.join(root, "shared"))
        File.chmod!(Path.join(root, "shared"), 0o755)
        root_mode = mode(root)

        assert {:ok, %{}} = Disk.upload("shared/a/b/test.txt", source("nested"), ctx)

        assert mode(Path.join(root, "shared/a")) == 0o700
        assert mode(Path.join(root, "shared/a/b")) == 0o700
        assert mode(Path.join(root, "shared")) == 0o755
        assert mode(root) == root_mode
      end

      test "a missing root is created owner-only", %{tmp_dir: tmp_dir} do
        root = Path.join(tmp_dir, "new/root")
        ctx = Context.new(root: root)

        assert {:ok, %{}} = Disk.upload("test.txt", source("hello"), ctx)
        assert mode(root) == 0o700
        assert mode(Path.join(tmp_dir, "new")) == 0o700
      end

      test "replacing a file tightens its mode", %{ctx: ctx, root: root} do
        path = Path.join(root, "test.txt")
        File.write!(path, "old")
        File.chmod!(path, 0o644)

        assert {:ok, %{}} = Disk.upload("test.txt", source("new"), ctx)
        assert File.read!(path) == "new"
        assert mode(path) == 0o600
      end

      test "a key that names a directory is refused and the directory keeps its mode", %{
        ctx: ctx,
        root: root
      } do
        File.mkdir!(Path.join(root, "dir"))
        File.chmod!(Path.join(root, "dir"), 0o755)

        assert {:error, %Error.Invalid{reason: :eisdir}} = Disk.upload("dir", source("data"), ctx)
        assert mode(Path.join(root, "dir")) == 0o755
      end

      test "owner_only: false leaves the modes to the process umask", %{root: root} do
        ctx = Context.new(root: root, owner_only: false)

        # What the umask gives a file and a directory created without the option.
        File.mkdir_p!(Path.join(root, "control/dir"))
        File.write!(Path.join(root, "control/file"), "x")

        assert {:ok, %{}} = Disk.upload("a/b/test.txt", source("hello"), ctx)

        assert mode(Path.join(root, "a/b/test.txt")) == mode(Path.join(root, "control/file"))
        assert mode(Path.join(root, "a/b")) == mode(Path.join(root, "control/dir"))
      end
    end
  end

  describe "upload/3 errors" do
    test "a source whose checksum does not match what was written is refused and leaves nothing",
         %{ctx: ctx, root: root} do
      source = mismatched_source("data")
      {:sha256, expected} = source.checksum
      actual = Base.encode64(:crypto.hash(:sha256, "data"))

      assert {:error,
              %Error.ChecksumMismatch{
                operation: :upload,
                key: "a/test.txt",
                algorithm: :sha256,
                expected: ^expected,
                actual: ^actual
              }} = Disk.upload("a/test.txt", source, ctx)

      assert File.ls!(Path.join(root, "a")) == []
    end

    test "a source that raises in the middle leaves the file the key held, and nothing else",
         %{ctx: ctx, root: root} do
      {:ok, _} = Disk.upload("test.txt", source("before"), ctx)

      body =
        Stream.map(["written ", "then"], fn
          "then" -> raise "the source broke"
          chunk -> chunk
        end)

      assert_raise RuntimeError, "the source broke", fn ->
        Disk.upload("test.txt", %{source("written then") | body: body}, ctx)
      end

      assert File.ls!(root) == ["test.txt"]
      assert File.read!(Path.join(root, "test.txt")) == "before"
    end

    test "a refused source leaves the file the key held", %{ctx: ctx, root: root} do
      {:ok, _} = Disk.upload("test.txt", source("before"), ctx)

      assert {:error, %Error.ChecksumMismatch{}} =
               Disk.upload("test.txt", mismatched_source("after"), ctx)

      assert File.ls!(root) == ["test.txt"]
      assert File.read!(Path.join(root, "test.txt")) == "before"
    end

    test "returns the error when a directory cannot be created", %{ctx: ctx, root: root} do
      File.write!(Path.join(root, "file"), "x")

      assert {:error, %Error.Invalid{operation: :upload, reason: :enotdir}} =
               Disk.upload("file/nested/test.txt", source("data"), ctx)
    end

    test "an invalid :owner_only option raises before anything is created", %{root: root} do
      ctx = Context.new(root: root, owner_only: nil)

      assert_raise ArgumentError, ~r/invalid :owner_only option nil/, fn ->
        Disk.upload("a/test.txt", source("data"), ctx)
      end

      refute File.exists?(Path.join(root, "a"))
    end
  end

  describe "write/4, which writes a file from chunks" do
    # Writes `chunks`, and returns `stop` in place of the chunk `:stop`
    defp writer(chunks, stop \\ nil) do
      fn file, write ->
        Enum.reduce_while(chunks, {:ok, file, :acc}, fn
          :stop, {:ok, _file, acc} ->
            {:halt, {:error, stop, acc}}

          chunk, {:ok, file, acc} ->
            case write.(file, chunk) do
              {:ok, file} -> {:cont, {:ok, file, acc}}
              {:error, reason} -> {:halt, {:error, reason, acc}}
            end
        end)
      end
    end

    defp accept_all(_byte_size, _sha256), do: :ok

    test "returns the size and the SHA-256 of what it wrote", %{ctx: ctx, root: root} do
      sha256 = Base.encode64(:crypto.hash(:sha256, "hello world"))

      assert {:ok, %{byte_size: 11, sha256: ^sha256}, :acc} =
               Disk.write("a/test.txt", ctx, writer(["hello", " ", "world"]), &accept_all/2)

      assert File.read!(Path.join(root, "a/test.txt")) == "hello world"
    end

    test "a failure half-way leaves no file and no file beside it", %{ctx: ctx, root: root} do
      assert {:error, :too_long, :acc} =
               Disk.write(
                 "a/test.txt",
                 ctx,
                 writer(["hello", :stop, "world"], :too_long),
                 &accept_all/2
               )

      assert File.ls!(Path.join(root, "a")) == []
    end

    test "with replace: false, leaves the file the key holds", %{ctx: ctx, root: root} do
      {:ok, _} = Disk.upload("test.txt", source("before"), ctx)

      assert {:error, :eexist, :acc} =
               Disk.write("test.txt", ctx, writer(["after"]), &accept_all/2, replace: false)

      assert File.ls!(root) == ["test.txt"]
      assert File.read!(Path.join(root, "test.txt")) == "before"

      assert {:ok, %{byte_size: 3}, :acc} =
               Disk.write("new.txt", ctx, writer(["new"]), &accept_all/2, replace: false)

      assert File.read!(Path.join(root, "new.txt")) == "new"
      assert Enum.sort(File.ls!(root)) == ["new.txt", "test.txt"]
    end

    test "a refusal of what was written leaves the file the key held", %{ctx: ctx, root: root} do
      {:ok, _} = Disk.upload("test.txt", source("before"), ctx)

      assert {:error, {:size, 5}, :acc} =
               Disk.write("test.txt", ctx, writer(["after"]), fn size, _ ->
                 {:error, {:size, size}}
               end)

      assert File.ls!(root) == ["test.txt"]
      assert File.read!(Path.join(root, "test.txt")) == "before"
    end
  end

  describe "direct_upload/3" do
    alias AshStorage.DirectUpload.Request

    setup %{root: root} do
      {:ok, ctx: Context.new(root: root, upload_url: "/storage/uploads/", upload_secret: @secret)}
    end

    defp token_claims(url) do
      %URI{query: query} = URI.parse(url)
      %{"token" => token} = URI.decode_query(query)
      {:ok, claims} = AshStorage.Token.verify(token, @secret, purpose: :upload)
      claims
    end

    test "a PUT of application/octet-stream to the key below :upload_url", %{ctx: ctx} do
      sha256 = Base.encode64(:crypto.hash(:sha256, "hello"))
      before = System.system_time(:second)

      assert {:ok, target} =
               Disk.direct_upload(
                 "covers/a b/été",
                 ctx,
                 %Request{byte_size: 5, checksum: {:sha256, sha256}, expires_in: 60}
               )

      assert %AshStorage.DirectUpload.Target{
               method: :put,
               headers: %{"content-type" => "application/octet-stream"},
               checksum_algorithm: :sha256
             } = target

      assert "/storage/uploads/covers/a%20b/%C3%A9t%C3%A9?token=" <> _ = target.url
      assert %{"s" => "covers/a b/été", "z" => 5, "c" => ^sha256} = token_claims(target.url)

      expires_at = DateTime.to_unix(target.expires_at)
      assert expires_at in (before + 60)..(System.system_time(:second) + 60)
    end

    test "names no MD5, and its target then verifies no checksum", %{ctx: ctx} do
      md5 = Base.encode64(:erlang.md5("hello"))

      assert {:ok, %{checksum_algorithm: nil} = target} =
               Disk.direct_upload("k", ctx, %Request{byte_size: 5, checksum: {:md5, md5}})

      refute Map.has_key?(token_claims(target.url), "c")
    end

    test "lives 900 seconds without :expires_in", %{ctx: ctx} do
      assert {:ok, target} = Disk.direct_upload("k", ctx, %Request{byte_size: 5})
      %{"i" => issued, "e" => expires} = token_claims(target.url)
      assert expires - issued == 900
    end

    test "a request without a size is Invalid", %{ctx: ctx} do
      assert {:error, %Error.Invalid{operation: :direct_upload, reason: :byte_size_required}} =
               Disk.direct_upload("k", ctx, %Request{})
    end

    test "a key outside the root is Invalid", %{ctx: ctx} do
      assert {:error, %Error.Invalid{operation: :direct_upload, reason: :invalid_key}} =
               Disk.direct_upload("../k", ctx, %Request{byte_size: 5})
    end

    test "without :upload_url or :upload_secret is Unsupported", %{root: root} do
      for opts <- [
            [upload_url: "/u"],
            [upload_url: "/u", url_secret: @secret],
            [upload_secret: @secret]
          ] do
        assert {:error, %Error.Unsupported{capability: :direct_upload}} =
                 Disk.direct_upload("k", Context.new([root: root] ++ opts), %Request{byte_size: 5})
      end
    end
  end

  describe "head/2" do
    test "reports the size and the SHA-256 of the file", %{ctx: ctx} do
      {:ok, _} = Disk.upload("test.txt", source("hello"), ctx)

      assert {:ok,
              %{
                byte_size: 5,
                checksum: {:sha256, sha256},
                content_type: nil
              }} = Disk.head("test.txt", ctx)

      assert sha256 == Base.encode64(:crypto.hash(:sha256, "hello"))
    end

    test "reports a file of several chunks, and an empty one", %{ctx: ctx, root: root} do
      # three chunks of 64 KiB and a part of one
      for data <- [:binary.copy("0123456789abcdef", 12_288) <> "tail", ""] do
        File.write!(Path.join(root, "test.bin"), data)

        assert Disk.head("test.bin", ctx) ==
                 {:ok,
                  %{
                    byte_size: byte_size(data),
                    checksum: {:sha256, Base.encode64(:crypto.hash(:sha256, data))},
                    content_type: nil
                  }}
      end
    end

    test "of a directory is NotFound", %{ctx: ctx, root: root} do
      File.mkdir_p!(Path.join(root, "dir"))
      assert {:error, %Error.NotFound{operation: :head, key: "dir"}} = Disk.head("dir", ctx)
    end
  end

  describe "stream/3, read to the end," do
    test "gives an existing file", %{ctx: ctx, root: root} do
      File.write!(Path.join(root, "test.txt"), "hello")
      assert {:ok, "hello"} = read(Disk, "test.txt", ctx)
    end

    test "returns error for missing file", %{ctx: ctx} do
      assert {:error, %Error.NotFound{operation: :stream, key: "nonexistent.txt"}} =
               read(Disk, "nonexistent.txt", ctx)
    end
  end

  describe "stream/3" do
    test "streams an existing file in chunks", %{ctx: ctx, root: root} do
      content = :crypto.strong_rand_bytes(200_000)
      File.write!(Path.join(root, "big.bin"), content)

      assert {:ok, stream} = Disk.stream("big.bin", ctx, [])
      chunks = Enum.to_list(stream)
      assert length(chunks) > 1
      assert Enum.all?(chunks, &(byte_size(&1) <= 65_536))
      assert IO.iodata_to_binary(chunks) == content
    end

    test "honors the :chunk_size service opt", %{root: root} do
      ctx = Context.new(root: root, base_url: "http://localhost:4000/storage", chunk_size: 4)
      File.write!(Path.join(root, "test.txt"), "hello world")

      assert {:ok, stream} = Disk.stream("test.txt", ctx, [])
      assert Enum.to_list(stream) == ["hell", "o wo", "rld"]
    end

    test "reads a range across chunks", %{root: root} do
      ctx = Context.new(root: root, base_url: "http://localhost:4000/storage", chunk_size: 4)
      File.write!(Path.join(root, "test.txt"), "hello world")

      read = fn range ->
        {:ok, stream} = Disk.stream("test.txt", ctx, range: range)
        Enum.to_list(stream)
      end

      assert read.({0, 4}) == ["hell", "o"]
      assert read.({3, 8}) == ["lo w", "or"]
      assert read.({6, nil}) == ["worl", "d"]
      assert read.({9, 100}) == ["ld"]
      assert read.({11, nil}) == []
      assert read.({20, 30}) == []
    end

    test "is lazy: nothing is read until the stream is consumed", %{ctx: ctx, root: root} do
      path = Path.join(root, "test.txt")
      File.write!(path, "hello")

      assert {:ok, stream} = Disk.stream("test.txt", ctx, [])
      File.write!(path, "changed")
      assert Enum.join(stream) == "changed"
    end

    test "raises an AshStorage error when the file is gone before it is read",
         %{ctx: ctx, root: root} do
      File.write!(Path.join(root, "test.txt"), "hello")

      assert {:ok, stream} = Disk.stream("test.txt", ctx, [])
      File.rm!(Path.join(root, "test.txt"))

      assert_raise Error.NotFound, fn -> Enum.to_list(stream) end
    end

    test "yields no chunks for an empty file", %{ctx: ctx, root: root} do
      File.write!(Path.join(root, "empty.txt"), "")

      assert {:ok, stream} = Disk.stream("empty.txt", ctx, [])
      assert Enum.to_list(stream) == []
    end

    test "returns not_found for a directory key", %{ctx: ctx, root: root} do
      File.mkdir_p!(Path.join(root, "a"))
      assert {:error, %Error.NotFound{}} = Disk.stream("a", ctx, [])
    end
  end

  describe "delete/2" do
    test "deletes an existing file", %{ctx: ctx, root: root} do
      path = Path.join(root, "test.txt")
      File.write!(path, "hello")

      assert :ok = Disk.delete("test.txt", ctx)
      refute File.exists?(path)
    end
  end

  describe "url/3" do
    test "generates a URL with the base_url and key", %{ctx: ctx} do
      assert url!(Disk, "abc/test.txt", ctx) == "http://localhost:4000/storage/abc/test.txt"
    end

    test "omits the filename when none is known", %{ctx: ctx} do
      assert url!(Disk, "abc123", ctx) == "http://localhost:4000/storage/abc123"
    end

    test "adds the URL options' filename as a query parameter", %{ctx: ctx} do
      assert url!(Disk, "abc123", ctx, filename: "photo.svg") ==
               "http://localhost:4000/storage/abc123?filename=photo.svg"
    end

    test "adds no filename to a key with a known extension", %{root: root} do
      ctx = Context.new(root: root, base_url: "/storage", filename: "configured.png")

      for key <- ["covers/3f9a.jpg", "3f9a.JPG", "3f9a.webp"] do
        assert url!(Disk, key, ctx, filename: "photo.png") == "/storage/" <> key
      end

      for key <- ["v1.jpg/3f9a", "3f9a.v2", "3f9a.bin"] do
        assert url!(Disk, key, ctx, filename: "photo.png") ==
                 "/storage/" <> key <> "?filename=photo.png"
      end
    end

    test "encodes the filename so that it round-trips", %{ctx: ctx} do
      filename = "icons/my arrow&more.svg"
      url = url!(Disk, "abc123", ctx, filename: filename)

      %URI{path: path, query: query} = URI.parse(url)
      assert path == "/storage/abc123"
      assert URI.decode_query(query) == %{"filename" => filename}
    end

    test "the URL options' filename wins over the :filename option, which stands without one",
         %{root: root} do
      ctx = Context.new(root: root, base_url: "/storage", filename: "configured.png")

      assert url!(Disk, "abc123", ctx, filename: "blob.png") ==
               "/storage/abc123?filename=blob.png"

      assert url!(Disk, "abc123", ctx) == "/storage/abc123?filename=configured.png"
    end

    test "ignores :original_filename", %{root: root} do
      ctx = Context.new(root: root, base_url: "/storage", original_filename: "photo.svg")

      assert url!(Disk, "abc123", ctx) == "/storage/abc123"
    end

    test "a signed URL is <base>/<key>?token= with the key and the blob's metadata", %{
      root: root
    } do
      ctx =
        Context.new(root: root, base_url: "http://localhost:4000/storage", url_secret: @secret)

      {url, claims} =
        signed_claims("tenant-1/abc123", ctx,
          filename: "photo.svg",
          content_type: "image/svg+xml"
        )

      assert url =~ ~r{\Ahttp://localhost:4000/storage/tenant-1/abc123\?token=v1\.[^&]+\z}

      assert %{"s" => "tenant-1/abc123", "f" => "photo.svg", "t" => "image/svg+xml"} = claims
      refute Map.has_key?(claims, "d")
      assert claims["e"] - claims["i"] == 3600
    end

    test "`expires_in` of the URL options shortens the URL's life and never lengthens it",
         %{root: root} do
      lifetime = fn service_opts, options ->
        ctx = Context.new([root: root, base_url: "/storage", url_secret: @secret] ++ service_opts)
        {_url, claims} = signed_claims("k", ctx, options)
        claims["e"] - claims["i"]
      end

      assert lifetime.([], []) == 3600
      assert lifetime.([], expires_in: 90) == 90
      assert lifetime.([], expires_in: 7200) == 3600
      assert lifetime.([expires_in: 600], expires_in: 90) == 90
      assert lifetime.([expires_in: 600], expires_in: 3600) == 600

      # an unsigned URL does not expire
      ctx = Context.new(root: root, base_url: "/storage")
      assert url!(Disk, "k", ctx, expires_in: 90) == "/storage/k"
    end

    test "the URL options win over the service options for a signed URL; nil leaves them",
         %{root: root} do
      ctx =
        Context.new(
          root: root,
          base_url: "/storage",
          url_secret: @secret,
          filename: "configured.png",
          content_type: "image/png",
          expires_in: 60
        )

      {_url, claims} =
        signed_claims("k", ctx,
          disposition: :attachment,
          filename: "blob.svg",
          content_type: "image/svg+xml"
        )

      assert %{"f" => "blob.svg", "t" => "image/svg+xml", "d" => "attachment"} = claims
      assert claims["e"] - claims["i"] == 60

      {_url, claims} = signed_claims("k", ctx)
      assert %{"f" => "configured.png", "t" => "image/png"} = claims
      refute Map.has_key?(claims, "d")
    end

    test "grants :url with a :base_url, and :url_disposition with a :url_secret too", %{
      root: root
    } do
      assert [:logical_checksum, :range] ==
               Disk.capabilities(Context.new(root: root))

      assert [:logical_checksum, :range, :url] ==
               Disk.capabilities(Context.new(root: root, base_url: "/s"))

      assert [:logical_checksum, :range, :url, :url_disposition] ==
               Disk.capabilities(Context.new(root: root, base_url: "/s", url_secret: @secret))
    end

    test "grants :direct_upload with an :upload_url and an :upload_secret", %{root: root} do
      refute :direct_upload in Disk.capabilities(Context.new(root: root, upload_url: "/u"))
      refute :direct_upload in Disk.capabilities(Context.new(root: root, upload_secret: @secret))

      assert :direct_upload in Disk.capabilities(
               Context.new(root: root, upload_url: "/u", upload_secret: @secret)
             )
    end

    test "without a :base_url is Invalid", %{root: root} do
      assert {:error, %AshStorage.Error.Invalid{operation: :url, reason: :missing_base_url}} =
               Disk.url("k", Context.new(root: root), %AshStorage.Service.UrlOptions{})
    end

    test "a list secret signs with its first entry", %{root: root} do
      ctx = Context.new(root: root, base_url: "/storage", url_secret: [@secret, "old-secret"])

      %URI{query: query} = URI.parse(url!(Disk, "k", ctx))
      token = URI.decode_query(query)["token"]

      assert {:ok, _} = AshStorage.Token.verify(token, @secret, purpose: :download)
      assert {:error, :invalid} = AshStorage.Token.verify(token, "old-secret", purpose: :download)
    end

    test "an MFA secret is resolved on every call", %{root: root} do
      ctx = Context.new(root: root, base_url: "/storage", url_secret: {__MODULE__, :secret, []})

      Process.put(:disk_test_secret, @secret)
      assert {_url, %{"s" => "k"}} = signed_claims("k", ctx)

      Process.put(:disk_test_secret, "rotated-secret")
      %URI{query: query} = URI.parse(url!(Disk, "k", ctx))
      token = URI.decode_query(query)["token"]
      assert {:ok, _} = AshStorage.Token.verify(token, "rotated-secret", purpose: :download)
    end
  end

  def secret, do: Process.get(:disk_test_secret)

  defp signed_claims(key, ctx, options \\ []) do
    url = url!(Disk, key, ctx, options)
    %URI{query: query} = URI.parse(url)
    params = URI.decode_query(query)
    assert Map.keys(params) == ["token"]

    {:ok, claims} =
      AshStorage.Token.verify(params["token"], ctx.service_opts[:url_secret], purpose: :download)

    {url, claims}
  end

  describe "errors" do
    test "a key that names a directory holds no file", %{ctx: ctx, root: root} do
      File.mkdir_p!(Path.join(root, "dir"))

      for read <- [&Disk.stream(&1, &2, []), &Disk.head/2, &Disk.file_path/2] do
        assert {:error, %Error.NotFound{key: "dir"}} = read.("dir", ctx)
      end
    end

    test "a key below a file holds no file, and deleting it is :ok", %{ctx: ctx, root: root} do
      File.write!(Path.join(root, "file.txt"), "hello")

      for read <- [&Disk.stream(&1, &2, []), &Disk.head/2, &Disk.file_path/2] do
        assert {:error, %Error.NotFound{key: "file.txt/below"}} = read.("file.txt/below", ctx)
      end

      assert :ok = Disk.delete("file.txt/below", ctx)
      assert File.read!(Path.join(root, "file.txt")) == "hello"
    end

    test "a file that cannot be read is denied before the first byte", %{ctx: ctx, root: root} do
      path = Path.join(root, "locked.txt")
      File.write!(path, "hello")
      File.chmod!(path, 0o000)
      on_exit(fn -> File.chmod(path, 0o600) end)

      # returned by stream/3 itself, not raised when the stream is read
      assert {:error, %Error.Denied{operation: :stream, key: "locked.txt", reason: :eacces}} =
               Disk.stream("locked.txt", ctx, [])

      assert {:error, %Error.Denied{operation: :stream, key: "locked.txt", reason: :eacces}} =
               read(Disk, "locked.txt", ctx)

      assert {:error, %Error.Denied{operation: :head, reason: :eacces}} =
               Disk.head("locked.txt", ctx)
    end

    test "without a :root every call is invalid" do
      ctx = Context.new(base_url: "/files")

      assert {:error, %Error.Invalid{reason: :missing_root}} =
               Disk.upload("k", source("data"), ctx)

      assert {:error, %Error.Invalid{reason: :missing_root}} = read(Disk, "k", ctx)
      assert {:error, %Error.Invalid{reason: :missing_root}} = Disk.head("k", ctx)
      assert {:error, %Error.Invalid{reason: :missing_root}} = Disk.delete("k", ctx)
    end

    test "any other file-system error is unavailable", %{ctx: ctx} do
      # A name longer than the file system allows: :enametoolong
      key = String.duplicate("a", 300)

      assert {:error, %Error.Unavailable{operation: :stream, key: ^key, reason: :enametoolong}} =
               read(Disk, key, ctx)
    end
  end

  describe "file_path/2" do
    test "returns the path and the stat of a regular file", %{ctx: ctx, root: root} do
      File.mkdir_p!(Path.join(root, "a"))
      File.write!(Path.join(root, "a/test.txt"), "hello")

      File.touch!(Path.join(root, "a/test.txt"), 1_700_000_000)

      assert {:ok, path, stat} = Disk.file_path("a/test.txt", ctx)
      assert File.read!(path) == "hello"
      assert %File.Stat{size: 5, mtime: 1_700_000_000} = stat
    end

    test "returns not_found for a missing file", %{ctx: ctx} do
      assert {:error, %Error.NotFound{}} = Disk.file_path("nonexistent.txt", ctx)
    end

    test "returns not_found for a directory", %{ctx: ctx, root: root} do
      File.mkdir_p!(Path.join(root, "a"))
      assert {:error, %Error.NotFound{}} = Disk.file_path("a", ctx)
    end
  end

  describe "unsafe keys" do
    # The service root is a subdirectory of tmp_dir, so every escape target
    # stays inside this test's tmp_dir.
    setup %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "root")
      File.mkdir_p!(root)

      outside = Path.join(tmp_dir, "outside.txt")
      File.write!(outside, "secret")

      # A symlink inside the root that points back out of it
      File.ln_s!(tmp_dir, Path.join(root, "escape"))

      ctx = Context.new(root: root, base_url: "http://localhost:4000/storage")
      {:ok, ctx: ctx, root: root, outside: outside}
    end

    test "upload/3 rejects them without writing outside the root", %{
      ctx: ctx,
      outside: outside,
      tmp_dir: tmp_dir
    } do
      for key <- unsafe_keys(outside) do
        assert {:error, %Error.Invalid{reason: :invalid_key}} =
                 Disk.upload(key, source("overwritten"), ctx),
               "key: #{key}"
      end

      assert File.read!(outside) == "secret"

      assert {:error, %Error.Invalid{reason: :invalid_key}} =
               Disk.upload("../new_dir/file.txt", source("data"), ctx)

      refute File.exists?(Path.join(tmp_dir, "new_dir"))
    end

    test "a whole read rejects them", %{ctx: ctx, outside: outside} do
      for key <- unsafe_keys(outside) do
        assert {:error, %Error.Invalid{reason: :invalid_key}} = read(Disk, key, ctx),
               "key: #{key}"
      end
    end

    test "stream/3 rejects them", %{ctx: ctx, outside: outside} do
      for key <- unsafe_keys(outside) do
        assert {:error, %Error.Invalid{reason: :invalid_key}} = Disk.stream(key, ctx, []),
               "key: #{key}"
      end
    end

    test "file_path/2 rejects them", %{ctx: ctx, outside: outside} do
      for key <- unsafe_keys(outside) do
        assert {:error, %Error.Invalid{reason: :invalid_key}} = Disk.file_path(key, ctx),
               "key: #{key}"
      end
    end

    test "head/2 rejects them", %{ctx: ctx, outside: outside} do
      for key <- unsafe_keys(outside) do
        assert {:error, %Error.Invalid{reason: :invalid_key}} = Disk.head(key, ctx), "key: #{key}"
      end
    end

    test "delete/2 rejects them without deleting outside the root", %{
      ctx: ctx,
      outside: outside
    } do
      for key <- unsafe_keys(outside) do
        assert {:error, %Error.Invalid{reason: :invalid_key}} = Disk.delete(key, ctx),
               "key: #{key}"
      end

      assert File.exists?(outside)
    end

    test "keys with .. that stay inside the root are allowed", %{ctx: ctx, root: root} do
      assert {:ok, %{}} = Disk.upload("a/../inside.txt", source("hello"), ctx)
      assert File.read!(Path.join(root, "inside.txt")) == "hello"
      assert {:ok, "hello"} = read(Disk, "b/../inside.txt", ctx)
    end
  end

  # Keys that resolve to `outside`, which sits next to the service root
  defp unsafe_keys(outside) do
    [
      "../outside.txt",
      "nested/../../outside.txt",
      "escape/outside.txt",
      outside
    ]
  end
end
