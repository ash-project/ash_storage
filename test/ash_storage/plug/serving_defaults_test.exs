defmodule AshStorage.Plug.ServingDefaultsTest do
  # Mutates application config; keep it out of the async pool.
  use ExUnit.Case, async: false

  import AshStorage.Test.PlugHelpers, only: [header: 2]

  import Plug.Test

  alias AshStorage.Operations
  alias AshStorage.Plug.DiskServe
  alias AshStorage.Test.ConfigurablePost

  @root Path.join(System.tmp_dir!(), "ash_storage_serving_defaults")
  @script "<script>alert(document.domain)</script>"

  setup do
    File.rm_rf!(@root)

    Application.put_env(:ash_storage, AshStorage.Test.Blob,
      services: [configurable: {AshStorage.Service.Disk, root: @root, base_url: "/files"}]
    )

    on_exit(fn ->
      Application.delete_env(:ash_storage, AshStorage.Test.Blob)
      File.rm_rf!(@root)
    end)
  end

  # Uploads a script under the given filename, claiming it is an image unless
  # told otherwise, and serves it through the URL the resource hands out.
  defp serve_upload(filename, plug_opts, content_type \\ "image/png") do
    post =
      ConfigurablePost
      |> Ash.Changeset.for_create(:create, %{title: "upload"})
      |> Ash.create!()

    {:ok, _} =
      Operations.attach(post, :avatar, @script, filename: filename, content_type: content_type)

    %{avatar_url: "/files" <> path} = Ash.load!(post, :avatar_url)

    conn(:get, path)
    |> DiskServe.call(DiskServe.init([root: @root] ++ plug_opts))
  end

  test "an uploaded HTML file is served as a download" do
    conn = serve_upload("evil.html", [])

    assert conn.status == 200
    assert conn.resp_body == @script
    assert header(conn, "content-type") =~ "text/html"
    assert header(conn, "content-disposition") == ~s(attachment; filename="evil.html")
    assert header(conn, "x-content-type-options") == "nosniff"
  end

  test "an uploaded SVG file is served as a download on an images mount" do
    conn = serve_upload("evil.svg", inline: :images)

    assert conn.status == 200
    assert header(conn, "content-type") =~ "image/svg+xml"
    assert header(conn, "content-disposition") == ~s(attachment; filename="evil.svg")
  end

  describe "with signed URLs" do
    @secret "serving-defaults-secret-32bytes!!"

    setup do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [
          configurable:
            {AshStorage.Service.Disk, root: @root, base_url: "/files", secret: @secret}
        ]
      )
    end

    test "the recorded content type lets a file without an extension render inline" do
      conn = serve_upload("photo", [secret: @secret, inline: :images], "image/png")

      assert conn.status == 200
      assert header(conn, "content-type") =~ "image/png"
      assert header(conn, "content-disposition") == ~s(inline; filename="photo")
    end

    test "an uploaded HTML file declared as HTML still downloads" do
      conn = serve_upload("evil.html", [secret: @secret, inline: :images], "text/html")

      assert conn.status == 200
      assert header(conn, "content-type") =~ "text/html"
      assert header(conn, "content-disposition") == ~s(attachment; filename="evil.html")
    end
  end

  describe "the key-only plugs on a registered service" do
    alias AshStorage.Plug.{Proxy, Redirect}

    defmodule NoServeByKey do
      @moduledoc false
      # Stores as the test service does, and needs more than a key to read
      use AshStorage.Test.DelegatingService

      @impl true
      def capabilities(_ctx), do: [:logical_checksum, :url]
    end

    def tenant_options(_tenant), do: []

    @by_name [blob_resource: AshStorage.Test.Blob, service: :configurable]

    defp put_file(root, key, content) do
      File.mkdir_p!(root)
      File.write!(Path.join(root, key), content)
    end

    defp configure(definition) do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: definition]
      )
    end

    test "Proxy and Redirect serve from the service the name resolves to" do
      put_file(@root, "photo.png", "png bytes")

      conn = conn(:get, "/photo.png") |> Proxy.call(Proxy.init(@by_name ++ [inline: :images]))
      assert conn.status == 200
      assert conn.resp_body == "png bytes"

      conn =
        conn(:get, "/photo.png") |> Redirect.call(Redirect.init(@by_name ++ [inline: :images]))

      assert conn.status == 302
      assert header(conn, "location") == "/files/photo.png"
    end

    test "a definition changed in the configuration is seen by the next request" do
      plug = Proxy.init(@by_name)
      put_file(@root, "doc.txt", "first root")
      assert (conn(:get, "/doc.txt") |> Proxy.call(plug)).resp_body == "first root"

      other = @root <> "_other"
      on_exit(fn -> File.rm_rf!(other) end)
      put_file(other, "doc.txt", "second root")
      configure({AshStorage.Service.Disk, root: other, base_url: "/files"})

      assert (conn(:get, "/doc.txt") |> Proxy.call(plug)).resp_body == "second root"
    end

    test "a Mirror by name reads through its children" do
      key = "mirrored/" <> AshStorage.generate_key()
      ctx = AshStorage.Service.Context.new([])
      {:ok, _} = AshStorage.Service.Test.upload(key, AshStorage.Service.Source.new("held"), ctx)

      plug = Proxy.init(blob_resource: AshStorage.Test.Blob, service: :mirrored)
      conn = conn(:get, "/" <> key) |> Proxy.call(plug)

      assert conn.status == 200
      assert conn.resp_body == "held"
    end

    test "init/1 refuses a name without :blob_resource and a tuple with :tenant_opts" do
      for plug <- [Proxy, Redirect] do
        assert_raise ArgumentError,
                     ~r/`service: :configurable` names a service, so it needs/,
                     fn ->
                       plug.init(service: :configurable)
                     end

        tenant_opts = {__MODULE__, :tenant_options, []}

        assert_raise ArgumentError, ~r/takes its options from the tenant/, fn ->
          plug.init(service: {AshStorage.Service.Disk, root: @root, tenant_opts: tenant_opts})
        end

        assert_raise ArgumentError, ~r/`:service` is required/, fn -> plug.init([]) end
      end
    end

    test "a request raises for an entry with :tenant_opts" do
      configure(
        {AshStorage.Service.Disk, root: @root, tenant_opts: {__MODULE__, :tenant_options, []}}
      )

      for plug <- [Proxy, Redirect] do
        assert_raise ArgumentError, ~r/:configurable takes its options from the tenant/, fn ->
          conn(:get, "/doc.txt") |> plug.call(plug.init(@by_name))
        end
      end
    end

    test "a request raises for a service that does not grant :serve_by_key" do
      configure({NoServeByKey, []})

      for plug <- [Proxy, Redirect] do
        assert_raise ArgumentError, ~r/NoServeByKey does not grant :serve_by_key/, fn ->
          conn(:get, "/doc.txt") |> plug.call(plug.init(@by_name))
        end
      end
    end

    test "a request raises for a name the blob resource does not declare" do
      plug = Proxy.init(blob_resource: AshStorage.Test.Blob, service: :never_declared)

      assert_raise ArgumentError, ~r/never_declared/, fn ->
        conn(:get, "/doc.txt") |> Proxy.call(plug)
      end
    end
  end
end
