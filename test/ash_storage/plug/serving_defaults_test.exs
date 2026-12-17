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
    alias AshStorage.Plug.Redirect

    defmodule NoServeByKey do
      @moduledoc false
      # Stores as the test service does, and needs more than a key to read
      use AshStorage.Test.DelegatingService

      @impl true
      def capabilities(_ctx), do: [:logical_checksum, :url]
    end

    def tenant_options(_tenant), do: []

    @by_name [blob_resource: AshStorage.Test.Blob, service: :configurable]

    defp configure(definition) do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: definition]
      )
    end

    defp redirect(path, opts),
      do: conn(:get, path) |> Redirect.call(Redirect.init(opts))

    test "Redirect redirects to the service the name resolves to" do
      conn = redirect("/photo.png", @by_name ++ [inline: :images])

      assert conn.status == 302
      assert header(conn, "location") == "/files/photo.png"
    end

    test "a definition changed in the configuration is seen by the next request" do
      plug = Redirect.init(@by_name ++ [inline: :images])

      assert header(conn(:get, "/photo.png") |> Redirect.call(plug), "location") ==
               "/files/photo.png"

      configure({AshStorage.Service.Disk, root: @root, base_url: "/other"})

      assert header(conn(:get, "/photo.png") |> Redirect.call(plug), "location") ==
               "/other/photo.png"
    end

    test "a Mirror by name redirects to its primary's URL" do
      key = "mirrored/" <> AshStorage.generate_key()
      conn = redirect("/" <> key, blob_resource: AshStorage.Test.Blob, service: :mirrored)

      assert conn.status == 302
      assert header(conn, "location") =~ "http://test.local/storage/" <> key <> "?"
    end

    test "init/1 refuses a name without :blob_resource and a tuple with :tenant_opts" do
      assert_raise ArgumentError,
                   ~r/`service: :configurable` names a service, so it needs/,
                   fn ->
                     Redirect.init(service: :configurable)
                   end

      tenant_opts = {__MODULE__, :tenant_options, []}

      assert_raise ArgumentError, ~r/takes its options from the tenant/, fn ->
        Redirect.init(service: {AshStorage.Service.Disk, root: @root, tenant_opts: tenant_opts})
      end

      assert_raise ArgumentError, ~r/`:service` is required/, fn -> Redirect.init([]) end
    end

    test "a request raises for an entry with :tenant_opts" do
      configure(
        {AshStorage.Service.Disk, root: @root, tenant_opts: {__MODULE__, :tenant_options, []}}
      )

      assert_raise ArgumentError, ~r/:configurable takes its options from the tenant/, fn ->
        redirect("/doc.txt", @by_name)
      end
    end

    test "a request raises for a service that does not grant :serve_by_key" do
      configure({NoServeByKey, []})

      assert_raise ArgumentError, ~r/NoServeByKey does not grant :serve_by_key/, fn ->
        redirect("/doc.txt", @by_name)
      end
    end

    test "a request raises for a name the blob resource does not declare" do
      assert_raise ArgumentError, ~r/never_declared/, fn ->
        redirect("/doc.txt", blob_resource: AshStorage.Test.Blob, service: :never_declared)
      end
    end
  end
end
