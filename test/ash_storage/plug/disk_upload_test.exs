defmodule AshStorage.Plug.DiskUploadTest do
  # A mount on a registered service is configured through the application's
  # environment, so the module is kept out of the async pool
  use ExUnit.Case, async: false

  import Bitwise
  import Plug.Test

  alias AshStorage.DirectUpload.Request
  alias AshStorage.Plug.DiskUpload
  alias AshStorage.Service.Context
  alias AshStorage.Service.Disk

  @moduletag :tmp_dir

  @secret "disk-upload-test-secret-0123456789abcdef"
  @data "hello"
  @sha256 Base.encode64(:crypto.hash(:sha256, @data))

  setup %{tmp_dir: tmp_dir} do
    root = Path.join(tmp_dir, "root")
    File.mkdir_p!(root)
    service = {Disk, root: root, upload_url: "/uploads", upload_secret: @secret}
    {:ok, root: root, service: service, ctx: Context.new(elem(service, 1))}
  end

  defp target!(ctx, key, request \\ []) do
    request = struct!(%Request{byte_size: byte_size(@data)}, request)
    {:ok, target} = Disk.direct_upload(key, ctx, request)
    target
  end

  # The request a client sends to `target`, below the mount
  defp request(target, body, headers \\ nil, method \\ :put) do
    path = String.replace_prefix(target.url, "/uploads", "")

    Enum.reduce(headers || target.headers, conn(method, path, body), fn {name, value}, conn ->
      Plug.Conn.put_req_header(conn, name, value)
    end)
  end

  defp call(conn, service, opts \\ []),
    do: DiskUpload.call(conn, DiskUpload.init([service: service] ++ opts))

  defp send_body(target, body, service, headers \\ nil),
    do: target |> request(body, headers) |> call(service)

  # Every file below `root`, the partial files beside a key included
  defp files(root) do
    root
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, root))
    |> Enum.sort()
  end

  defp token(claims, opts \\ []),
    do: AshStorage.Token.sign(claims, @secret, [purpose: :upload] ++ opts)

  describe "a target" do
    test "takes the declared bytes: 201, an empty body, the file under the key",
         %{root: root, service: service, ctx: ctx} do
      conn = send_body(target!(ctx, "covers/a b/été"), @data, service)

      assert conn.status == 201
      assert conn.resp_body == ""
      assert conn.halted
      assert Plug.Conn.get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      assert File.read!(Path.join(root, "covers/a b/été")) == @data
      assert files(root) == ["covers/a b/été"]
    end

    test "takes the declared SHA-256", %{root: root, service: service, ctx: ctx} do
      target = target!(ctx, "k", checksum: {:sha256, @sha256})

      assert send_body(target, @data, service).status == 201
      assert File.read!(Path.join(root, "k")) == @data
    end

    test "writes with the modes of upload/3", %{root: root, service: service, ctx: ctx} do
      assert send_body(target!(ctx, "a/b/k"), @data, service).status == 201

      assert (File.stat!(Path.join(root, "a/b/k")).mode &&& 0o777) == 0o600
      assert (File.stat!(Path.join(root, "a/b")).mode &&& 0o777) == 0o700
    end

    test "takes a body that arrives in several reads", %{root: root, service: service, ctx: ctx} do
      data = :binary.copy("0123456789", 250_000)
      sha256 = Base.encode64(:crypto.hash(:sha256, data))
      target = target!(ctx, "large", byte_size: byte_size(data), checksum: {:sha256, sha256})

      assert send_body(target, data, service).status == 201
      assert File.read!(Path.join(root, "large")) == data
    end

    test "takes a body without Content-Length", %{root: root, service: service, ctx: ctx} do
      conn = target!(ctx, "k") |> request(@data) |> Plug.Conn.delete_req_header("content-length")

      assert call(conn, service).status == 201
      assert File.read!(Path.join(root, "k")) == @data
    end

    test "is used once: 409 when the key holds a file", %{root: root, service: service, ctx: ctx} do
      target = target!(ctx, "k")

      assert send_body(target, @data, service).status == 201
      assert send_body(target, "jello", service).status == 409
      assert File.read!(Path.join(root, "k")) == @data
    end

    test "takes an upload again once the file under the key is deleted, while it is valid",
         %{root: root, service: service, ctx: ctx} do
      target = target!(ctx, "k")

      assert send_body(target, @data, service).status == 201
      :ok = Disk.delete("k", ctx)
      assert send_body(target, "jello", service).status == 201
      assert File.read!(Path.join(root, "k")) == "jello"
    end
  end

  describe "a request is refused" do
    test "405 for a method other than PUT", %{service: service, ctx: ctx} do
      target = target!(ctx, "k")

      for method <- [:get, :post, :head, :delete] do
        conn = target |> request(@data, nil, method) |> call(service)
        assert conn.status == 405
        assert Plug.Conn.get_resp_header(conn, "allow") == ["PUT"]
      end
    end

    test "404 for a path that is not a key", %{root: root, service: service} do
      for path <- ["/", "/a/../k", "/%2e%2e/k", "/a%00b"] do
        conn =
          conn(:put, path <> "?token=" <> token(%{"s" => "k", "z" => 5}), @data)
          |> Plug.Conn.put_req_header("content-type", "application/octet-stream")
          |> call(service)

        assert conn.status == 404, path
      end

      assert files(root) == []
    end

    test "404 for a key the service would not keep inside its root",
         %{root: root, service: service, tmp_dir: tmp_dir} do
      File.ln_s!(tmp_dir, Path.join(root, "escape"))

      target = %{
        url: "/uploads/escape/x?token=" <> token(%{"s" => "escape/x", "z" => 5}),
        headers: %{"content-type" => "application/octet-stream"}
      }

      assert send_body(target, @data, service).status == 404
      refute File.exists?(Path.join(tmp_dir, "x"))
    end

    test "403 without a token, or with one that is not the key's", %{
      root: root,
      service: service,
      ctx: ctx
    } do
      target = target!(ctx, "k")
      [path, _token] = String.split(target.url, "?token=")
      download = AshStorage.Token.sign(%{"s" => "k"}, @secret, purpose: :download)

      other_secret =
        AshStorage.Token.sign(%{"s" => "k", "z" => 5}, "another-secret", purpose: :upload)

      for url <- [
            path,
            path <> "?token=",
            path <> "?token=garbage",
            path <> "?token=" <> download,
            path <> "?token=" <> other_secret,
            path <> "?token=" <> token(%{"s" => "other", "z" => 5}),
            path <> "?token=" <> token(%{"s" => "k", "z" => 5}, issued_at: 0, expires_in: 60)
          ] do
        assert send_body(%{target | url: url}, @data, service).status == 403, url
      end

      assert files(root) == []
    end

    test "403 for a target issued for longer than :max_lifetime_seconds",
         %{service: service, ctx: ctx} do
      target = target!(ctx, "k", expires_in: 120)

      assert target
             |> request(@data)
             |> call(service, max_lifetime_seconds: 60)
             |> Map.get(:status) ==
               403

      assert target
             |> request(@data)
             |> call(service, max_lifetime_seconds: 120)
             |> Map.get(:status) ==
               201
    end

    test "415 for a body that is not application/octet-stream", %{
      root: root,
      service: service,
      ctx: ctx
    } do
      target = target!(ctx, "k")

      for headers <- [
            [],
            [{"content-type", "application/json"}],
            [{"content-type", "text/plain"}]
          ] do
        assert send_body(target, @data, service, headers).status == 415
      end

      assert files(root) == []
    end

    test "413 for a Content-Length over the declared size, 400 under it",
         %{root: root, service: service, ctx: ctx} do
      target = target!(ctx, "k")

      for {length, status} <- [{"6", 413}, {"4", 400}, {"five", 400}] do
        conn =
          target
          |> request(@data)
          |> Plug.Conn.put_req_header("content-length", length)
          |> call(service)

        assert conn.status == status, length
      end

      assert files(root) == []
    end

    test "413 for a body over the declared size, with nothing left",
         %{root: root, service: service, ctx: ctx} do
      target = target!(ctx, "k")
      large = :binary.copy("x", 2_500_000)

      for body <- ["hello!", large] do
        conn = target |> request(body) |> Plug.Conn.delete_req_header("content-length")
        assert call(conn, service).status == 413
      end

      assert files(root) == []
    end

    test "400 for a body under the declared size, with nothing left",
         %{root: root, service: service, ctx: ctx} do
      conn = target!(ctx, "k") |> request("hell") |> Plug.Conn.delete_req_header("content-length")

      assert call(conn, service).status == 400
      assert files(root) == []
    end

    test "422 for a body of another SHA-256, with nothing left",
         %{root: root, service: service, ctx: ctx} do
      target = target!(ctx, "k", checksum: {:sha256, @sha256})

      assert send_body(target, "jello", service).status == 422
      assert files(root) == []
    end

    test "409 for a file stored under the key while the body is read, which is kept",
         %{root: root, service: service, ctx: ctx} do
      path = Path.join(root, "a/k")
      conn = target!(ctx, "a/k") |> request(@data)
      conn = %{conn | adapter: {__MODULE__.RacingBody, {:race, path, @data}}}

      assert call(conn, service).status == 409
      assert File.read!(path) == "other"
      assert files(root) == ["a/k"]
    end

    test "a body that cannot be read leaves nothing", %{root: root, service: service, ctx: ctx} do
      conn = target!(ctx, "k") |> request(@data) |> Plug.Conn.delete_req_header("content-length")
      conn = %{conn | adapter: {__MODULE__.FailingBody, :state}}

      assert call(conn, service).status == 400
      assert files(root) == []
    end
  end

  describe "behind Plug.Parsers" do
    defmodule Router do
      @moduledoc false
      use Plug.Builder

      plug(Plug.Parsers, parsers: [:json, :urlencoded], pass: ["*/*"], json_decoder: Jason)
      plug(:upload)

      def upload(conn, _opts),
        do: DiskUpload.call(conn, DiskUpload.init(service: conn.private.service))
    end

    defp through_parsers(target, body, service, content_type) do
      target
      |> request(body, [{"content-type", content_type}])
      |> Plug.Conn.put_private(:service, service)
      |> Router.call([])
    end

    test "a body sent as JSON is 415", %{root: root, service: service, ctx: ctx} do
      target = target!(ctx, "k", byte_size: 13)

      assert through_parsers(target, ~s({"a":"hello"}), service, "application/json").status ==
               415

      assert files(root) == []
    end

    test "a body sent as application/octet-stream is written", %{
      root: root,
      service: service,
      ctx: ctx
    } do
      conn = through_parsers(target!(ctx, "k"), @data, service, "application/octet-stream")

      assert conn.status == 201
      assert File.read!(Path.join(root, "k")) == @data
    end
  end

  describe "the mount" do
    test "refuses a service whose options come from the tenant", %{root: root} do
      assert_raise ArgumentError, ~r/:tenant_opts/, fn ->
        DiskUpload.init(
          service:
            {Disk,
             root: root,
             upload_url: "/u",
             upload_secret: @secret,
             tenant_opts: {__MODULE__, :x, []}}
        )
      end
    end

    test "refuses a service other than Disk" do
      assert_raise ArgumentError, ~r/AshStorage.Service.Disk only/, fn ->
        DiskUpload.init(service: {AshStorage.Service.Test, []})
      end
    end

    test "refuses a service named by a blob resource that is not Disk, on a request",
         %{ctx: ctx} do
      opts = DiskUpload.init(blob_resource: AshStorage.Test.Blob, service: :test)
      conn = request(target!(ctx, "k"), @data)

      assert_raise ArgumentError, ~r/AshStorage.Service.Disk only/, fn ->
        DiskUpload.call(conn, opts)
      end
    end

    test "refuses a Disk service without :upload_url or :upload_secret, on a request",
         %{root: root, ctx: ctx} do
      conn = request(target!(ctx, "k"), @data)

      assert_raise ArgumentError, ~r/does not grant :direct_upload/, fn ->
        call(conn, {Disk, root: root, upload_secret: @secret})
      end
    end

    test "refuses an option it does not know, or an invalid :max_lifetime_seconds",
         %{service: service} do
      assert_raise ArgumentError, ~r/unknown options \[:secret\]/, fn ->
        DiskUpload.init(service: service, secret: @secret)
      end

      assert_raise ArgumentError, ~r/invalid :max_lifetime_seconds option 0/, fn ->
        DiskUpload.init(service: service, max_lifetime_seconds: 0)
      end
    end
  end

  describe "a mount on a registered service" do
    setup %{root: root} do
      configure({Disk, root: root, upload_url: "/uploads", upload_secret: @secret})
      on_exit(fn -> Application.delete_env(:ash_storage, AshStorage.Test.Blob) end)
    end

    def tenant_options(_tenant), do: []

    @by_name [blob_resource: AshStorage.Test.Blob, service: :configurable]

    defp configure(definition) do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: definition]
      )
    end

    test "takes an upload for the Disk service the name resolves to",
         %{root: root, ctx: ctx} do
      conn = request(target!(ctx, "k"), @data)

      assert DiskUpload.call(conn, DiskUpload.init(@by_name)).status == 201
      assert File.read!(Path.join(root, "k")) == @data
    end

    test "a definition changed in the configuration is seen by the next request",
         %{root: root, ctx: ctx, tmp_dir: tmp_dir} do
      opts = DiskUpload.init(@by_name)
      assert DiskUpload.call(request(target!(ctx, "a"), @data), opts).status == 201

      other = Path.join(tmp_dir, "other")
      configure({Disk, root: other, upload_url: "/uploads", upload_secret: @secret})

      assert DiskUpload.call(request(target!(ctx, "b"), @data), opts).status == 201
      assert files(root) == ["a"]
      assert files(other) == ["b"]
    end

    test "init/1 refuses a name without :blob_resource, and a mount without :service" do
      assert_raise ArgumentError, ~r/`service: :configurable` names a service, so it needs/, fn ->
        DiskUpload.init(service: :configurable)
      end

      assert_raise ArgumentError, ~r/`:service` is required/, fn -> DiskUpload.init([]) end
    end

    test "a request raises for an entry with :tenant_opts", %{root: root, ctx: ctx} do
      configure(
        {Disk,
         root: root,
         upload_url: "/uploads",
         upload_secret: @secret,
         tenant_opts: {__MODULE__, :tenant_options, []}}
      )

      assert_raise ArgumentError, ~r/:configurable takes its options from the tenant/, fn ->
        DiskUpload.call(request(target!(ctx, "k"), @data), DiskUpload.init(@by_name))
      end
    end

    test "a request raises for a name the blob resource does not declare", %{ctx: ctx} do
      opts = DiskUpload.init(blob_resource: AshStorage.Test.Blob, service: :never_declared)

      assert_raise ArgumentError, ~r/never_declared/, fn ->
        DiskUpload.call(request(target!(ctx, "k"), @data), opts)
      end
    end
  end

  defmodule RacingBody do
    @moduledoc false
    # A connection that, at the first read of its body, stores a file under
    # the key, as another request to the same target would
    def read_req_body({:race, path, body}, _opts) do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "other")
      {:ok, body, :done}
    end

    def send_resp(state, _status, _headers, body), do: {:ok, body, state}
  end

  defmodule FailingBody do
    @moduledoc false
    # A connection whose body is closed after the first piece
    def read_req_body(:state, _opts), do: {:more, "he", :closed}
    def read_req_body(:closed, _opts), do: {:error, :closed}
    def send_resp(state, _status, _headers, body), do: {:ok, body, state}
  end
end
