defmodule AshStorage.Plug.BlobsRedirectTest do
  # `AshStorage.Plug.Blobs` with `:redirect`: a GET for a blob of a listed
  # service is sent to the service's URL
  use AshStorage.StorageCase, async: false

  require Ash.Query

  import AshStorage.Test.Helpers, only: [source: 1, signing_secret: 0]
  import AshStorage.Test.PlugHelpers, only: [header: 2]
  import ExUnit.CaptureLog
  import Plug.Test

  alias AshStorage.Operations
  alias AshStorage.Pipeline.Rows
  alias AshStorage.Plug.Blobs
  alias AshStorage.Service.Context
  alias AshStorage.Service.UrlOptions
  alias AshStorage.Token

  # Reads as the Test service does, and gives URLs as it does, but cannot
  # force a download
  defmodule NoDispositionService do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def capabilities(_ctx), do: [:url]

    @impl true
    def stream(key, ctx, opts), do: AshStorage.Service.Test.stream(key, ctx, opts)

    @impl true
    def url(key, ctx, options), do: AshStorage.Service.Test.url(key, ctx, options)
  end

  # Gives no URL; tells the test about each read
  defmodule NoUrlService do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def capabilities(_ctx), do: [:range]

    @impl true
    def stream(key, _ctx, _opts) do
      send(self(), {:stream, key})
      {:ok, ["never sent"]}
    end
  end

  # Has no file for any key when asked for a URL
  defmodule MissingUrlService do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def capabilities(_ctx), do: [:url, :url_disposition]

    @impl true
    def url(key, _ctx, _options),
      do: {:error, %AshStorage.Error.NotFound{operation: :url, key: key}}
  end

  # Gives a URL in a shape `url/3` must not return
  defmodule BadUrlService do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def capabilities(_ctx), do: [:url, :url_disposition]

    @impl true
    def url(_key, _ctx, _options),
      do: {:ok, URI.parse("https://bad.storage.test/file?sig=returned-signature")}
  end

  # Cannot make a URL: its credentials are missing
  defmodule FailingUrlService do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def capabilities(_ctx), do: [:url, :url_disposition]

    @impl true
    def url(key, _ctx, _options),
      do:
        {:error,
         %AshStorage.Error.Invalid{operation: :url, key: key, reason: :missing_credentials}}
  end

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.Plug.BlobsRedirectTest.Post,
      base_url: "/blobs",
      services: [
        sent: {AshStorage.Service.Test, []},
        no_disposition: {AshStorage.Plug.BlobsRedirectTest.NoDispositionService, []},
        no_url: {AshStorage.Plug.BlobsRedirectTest.NoUrlService, []},
        missing: {AshStorage.Plug.BlobsRedirectTest.MissingUrlService, []},
        bad_url: {AshStorage.Plug.BlobsRedirectTest.BadUrlService, []},
        azure:
          {AshStorage.Service.AzureBlob,
           [
             account: "myaccount",
             container: "uploads",
             presigned: true,
             account_key: Base.encode64("test account key")
           ]},
        azure_sas:
          {AshStorage.Service.AzureBlob,
           [
             account: "myaccount",
             container: "uploads",
             presigned: true,
             sas_token: "?sv=2020-12-06&sp=r&sig=configured-signature"
           ]},
        mirror: {AshStorage.Service.Mirror, primary: :sent, mirrors: [:no_disposition]},
        mirror_sas: {AshStorage.Service.Mirror, primary: :azure_sas, mirrors: [:sent]},
        failing: {AshStorage.Plug.BlobsRedirectTest.FailingUrlService, []}
      ]
  end

  defmodule TenantStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      attachment: false,
      base_url: "/blobs",
      multitenancy: :context,
      services: [
        per_tenant:
          {AshStorage.Service.Test,
           tenant_opts: {AshStorage.Plug.BlobsRedirectTest, :tenant_options, []}}
      ]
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
      service :test
      serve_through :app
      blob_resource AshStorage.Plug.BlobsRedirectTest.Storage.Blob
      attachment_resource AshStorage.Plug.BlobsRedirectTest.Storage.Attachment

      has_one_attached :doc do
        variant :upper, AshStorage.Test.UppercaseVariant, generate: :on_demand
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  def tenant_options(tenant), do: [base_url: "http://#{tenant}.storage.test"]

  @opts [
    blob_resource: Storage.Blob,
    redirect: [:test, :no_disposition, :no_url, :missing, :failing]
  ]

  defp stored!(data, attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          key: "blobs/#{System.unique_integer([:positive])}",
          filename: "report.pdf",
          content_type: "application/pdf",
          byte_size: byte_size(data),
          service_name: "test"
        },
        attrs
      )

    {:ok, _} = AshStorage.Service.Test.upload(attrs.key, source(data), Context.new([]))
    {:ok, blob} = Rows.create_blob(Storage.Blob, attrs, :stored, [])
    blob
  end

  # The path below the mount of a URL of the blob, with the claims given
  defp path(blob, opts \\ []) do
    claims =
      %{"b" => to_string(blob.id), "m" => inspect(blob.__struct__)}
      |> put_claim("d", opts[:disposition])
      |> put_claim("n", opts[:tenant])

    token =
      Token.sign(
        claims,
        signing_secret(),
        [purpose: :serve_blob] ++ Keyword.take(opts, [:expires_in])
      )

    "/" <> token <> "/" <> blob.filename
  end

  defp put_claim(claims, _name, nil), do: claims
  defp put_claim(claims, name, value), do: Map.put(claims, name, to_string(value))

  defp request(path, opts \\ @opts, method \\ :get, headers \\ []) do
    conn =
      Enum.reduce(headers, conn(method, path), fn {name, value}, conn ->
        Plug.Conn.put_req_header(conn, name, value)
      end)

    Blobs.call(conn, Blobs.init(opts))
  end

  # The location's path and query
  defp location(conn) do
    uri = URI.parse(header(conn, "location"))
    {uri.path, URI.decode_query(uri.query || "")}
  end

  defp assert_refused(conn, status) do
    assert conn.status == status
    assert header(conn, "cache-control") == "no-store"
    assert header(conn, "location") == nil
    assert header(conn, "content-disposition") == nil
  end

  test "a blob of a listed service is redirected, with the row's name and type" do
    blob = stored!("%PDF")
    conn = request(path(blob))

    assert conn.status == 302
    assert conn.resp_body == ""

    assert {"/storage/" <> key, query} = location(conn)
    assert key == blob.key

    assert %{
             "disposition" => "attachment",
             "filename" => "report.pdf",
             "content_type" => "application/pdf"
           } = query
  end

  test "a blob of a service that is not listed is sent" do
    blob = stored!("%PDF")
    conn = request(path(blob), blob_resource: Storage.Blob, redirect: [:sent])

    assert conn.status == 200
    assert conn.resp_body == "%PDF"
    assert header(conn, "location") == nil
  end

  test "an allowed type is redirected inline" do
    blob = stored!("png", %{filename: "a.png", content_type: "image/png"})
    conn = request(path(blob), Keyword.put(@opts, :inline, :images))

    assert conn.status == 302
    assert {_path, %{"disposition" => "inline", "content_type" => "image/png"}} = location(conn)

    # a URL that asks for a download is redirected to one
    conn = request(path(blob, disposition: :attachment), Keyword.put(@opts, :inline, :images))
    assert {_path, %{"disposition" => "attachment"}} = location(conn)
  end

  test "a download the URL cannot force is a 502, logged" do
    blob = stored!("%PDF", %{service_name: "no_disposition"})

    log =
      capture_log(fn ->
        conn = request(path(blob))
        assert_refused(conn, 502)
        assert conn.resp_body == "Bad Gateway"
      end)

    assert log =~ inspect(blob.id)
    assert log =~ ":no_disposition, which does not grant :url_disposition"
    refute log =~ "/storage/"
  end

  test "an allowed type is redirected over a service that cannot force a download" do
    blob =
      stored!("png", %{
        filename: "a.png",
        content_type: "image/png",
        service_name: "no_disposition"
      })

    conn = request(path(blob), Keyword.put(@opts, :inline, :images))

    assert conn.status == 302
    assert {"/storage/" <> _key, _query} = location(conn)
  end

  test "a service without `:url` is a 502, logged, and no byte is sent" do
    blob = stored!("%PDF", %{service_name: "no_url"})
    {:ok, "/blobs" <> url} = Operations.blob_url(blob, serve_through: :app)
    [_, token, _name] = String.split(url, "/")

    log =
      capture_log(fn ->
        conn = request(url, Keyword.put(@opts, :inline, :documents))
        assert_refused(conn, 502)
        assert conn.resp_body == "Bad Gateway"
        assert header(conn, "content-length") == nil
      end)

    refute_received {:stream, _key}
    assert log =~ inspect(blob.id)
    assert log =~ ":no_url, which does not grant :url"
    refute log =~ token
  end

  test "`NotFound` from `url/3` is a 404" do
    blob = stored!("%PDF", %{service_name: "missing"})

    log = capture_log(fn -> assert_refused(request(path(blob)), 404) end)
    assert log =~ "its service has no file for it"
  end

  test "an error of `url/3` is a 502, logged" do
    blob = stored!("%PDF", %{service_name: "failing"})

    log = capture_log(fn -> assert_refused(request(path(blob)), 502) end)
    assert log =~ inspect(blob.id)
    assert log =~ "its service gave no URL to redirect to"
    assert log =~ "missing_credentials"
  end

  test "the redirect is not kept by a cache" do
    conn = request(path(stored!("%PDF")))

    assert conn.status == 302
    assert header(conn, "cache-control") == "no-store"
    assert header(conn, "referrer-policy") == "no-referrer"
    assert header(conn, "x-content-type-options") == "nosniff"
    assert header(conn, "etag") == nil
    assert header(conn, "accept-ranges") == nil
    assert header(conn, "content-disposition") == nil
  end

  test "`If-None-Match` is answered before the redirect" do
    blob = stored!("%PDF", %{checksum: "sha256:abc"})
    conn = request(path(blob), @opts, :get, [{"if-none-match", ~s("sha256:abc")}])

    assert conn.status == 304
    assert header(conn, "location") == nil
    assert header(conn, "etag") == ~s("sha256:abc")
  end

  test "a `HEAD` is answered from the row" do
    blob = stored!("%PDF")
    conn = request(path(blob), @opts, :head)

    assert conn.status == 200
    assert header(conn, "location") == nil
    assert header(conn, "content-length") == "4"
    assert header(conn, "content-type") =~ "application/pdf"
  end

  test "a `Range` is left to the service" do
    blob = stored!("%PDF")

    for range <- ["bytes=1-2", "bytes=100-"] do
      conn = request(path(blob), @opts, :get, [{"range", range}])

      assert conn.status == 302
      assert header(conn, "content-range") == nil
    end
  end

  test "a variant is generated, then redirected to" do
    post = Ash.create!(Post, %{})

    {:ok, %{blob: source}} =
      Operations.attach(post, :doc, "hello", filename: "a.txt", content_type: "text/plain")

    %{doc_upper_url: "/blobs" <> url} = Ash.load!(post, [:doc_upper_url])
    conn = request(url, Keyword.put(@opts, :inline, ["text/plain"]))

    variant =
      Storage.Blob
      |> Ash.Query.filter(variant_of_blob_id == ^source.id and variant_name == "upper")
      |> Ash.read_one!(action: :read_blobs, authorize?: false)

    assert variant.state == :stored
    assert conn.status == 302
    assert {"/storage/" <> key, %{"disposition" => "inline"}} = location(conn)
    assert key == variant.key
    assert {:ok, "HELLO"} = Operations.download(variant)
  end

  test "a blob in a tenant, over `:tenant_opts`" do
    key = "tenant/#{System.unique_integer([:positive])}"
    {:ok, _} = AshStorage.Service.Test.upload(key, source("data"), Context.new([]))

    {:ok, blob} =
      Rows.create_blob(
        TenantStorage.Blob,
        %{
          key: key,
          filename: "t.txt",
          content_type: "text/plain",
          byte_size: 4,
          service_name: "per_tenant"
        },
        :stored,
        tenant: "org_a"
      )

    conn =
      request(path(blob, tenant: "org_a"),
        blob_resource: TenantStorage.Blob,
        redirect: [:per_tenant]
      )

    assert conn.status == 302
    assert header(conn, "location") =~ "http://org_a.storage.test/" <> key
  end

  test "the service's URL does not outlive the token, but for a minute" do
    blob = stored!("%PDF")

    lifetime = fn expires_in ->
      conn = request(path(blob, expires_in: expires_in))
      {_path, %{"expires_in" => seconds}} = location(conn)
      String.to_integer(seconds)
    end

    # what is left of the token, to the second the request is answered in
    assert lifetime.(600) in 599..600
    assert lifetime.(30) == 60
    assert lifetime.(1) == 60
    assert lifetime.(10 * 365 * 86_400) in (10 * 365 * 86_400 - 1)..(10 * 365 * 86_400)
  end

  test "the filename is cleaned as for the header the plug would have sent" do
    filename = ~s(a"b\r\nSet-Cookie: x=1\\c.pdf)
    blob = stored!("%PDF", %{filename: filename})
    [_, token, _name] = String.split(path(blob), "/", parts: 3)

    conn = request("/" <> token <> "/doc.pdf")
    assert {_path, %{"filename" => sent}} = location(conn)
    assert sent == "abSet-Cookie: x=1c.pdf"

    # and in the SAS that Azure signs
    blob = stored!("%PDF", %{filename: filename, service_name: "azure"})
    [_, token, _name] = String.split(path(blob), "/", parts: 3)
    conn = request("/" <> token <> "/doc.pdf", blob_resource: Storage.Blob, redirect: [:azure])

    assert conn.status == 302
    assert {"/uploads/" <> _key, %{"rscd" => rscd}} = location(conn)
    assert rscd == ~s(attachment; filename="abSet-Cookie: x=1c.pdf")
  end

  test "a refused token is a 403, and no redirect" do
    blob = stored!("%PDF")
    [_, token, name] = String.split(path(blob), "/")
    [version, payload, signature] = String.split(token, ".")
    tampered = Enum.join([version, payload, String.reverse(signature)], ".")

    for token <- [tampered, "not-a-token"] do
      assert_refused(request("/" <> token <> "/" <> name), 403)
    end
  end

  test "a pending or a purging blob is a 404, and no redirect" do
    {:ok, pending} =
      Rows.create_blob(
        Storage.Blob,
        %{
          key: "pending/#{System.unique_integer([:positive])}",
          filename: "p.pdf",
          service_name: "test"
        },
        :pending,
        []
      )

    purging =
      stored!("%PDF")
      |> Ash.Changeset.for_update(:update_blob, %{})
      |> Ash.Changeset.force_change_attribute(:state, :purging)
      |> Ash.update!(authorize?: false)

    for blob <- [pending, purging] do
      assert_refused(request(path(blob)), 404)
    end
  end

  test "a Mirror passes `expires_in` to its primary" do
    blob = stored!("%PDF", %{service_name: "mirror"})
    conn = request(path(blob, expires_in: 600), blob_resource: Storage.Blob, redirect: [:mirror])

    assert conn.status == 302
    assert {"/storage/" <> _key, %{"expires_in" => seconds}} = location(conn)
    assert String.to_integer(seconds) in 599..600
  end

  test "Azure with a configured SAS token gives no URL with a limit: a 502, logged" do
    sas_token = "?sv=2020-12-06&sp=r&sig=configured-signature"

    for service <- ["azure_sas", "mirror_sas"] do
      blob =
        stored!("png", %{
          filename: "a.png",
          content_type: "image/png",
          service_name: service
        })

      log =
        capture_log(fn ->
          conn =
            request(path(blob),
              blob_resource: Storage.Blob,
              inline: :images,
              redirect: [String.to_existing_atom(service)]
            )

          assert_refused(conn, 502)
          refute conn.resp_body =~ "configured-signature"
        end)

      assert log =~ inspect(blob.id)
      assert log =~ "its service gave no URL to redirect to"
      assert log =~ "expires_in_with_sas_token"
      refute log =~ "configured-signature"
      refute log =~ sas_token
      refute log =~ "http"
      # the Mirror does not fall back to the URL of another child
      refute log =~ "/storage/"
    end
  end

  test "a `url/3` that returns something other than a URL or an error is a 502, logged" do
    blob = stored!("%PDF", %{service_name: "bad_url"})

    log =
      capture_log(fn ->
        assert_refused(
          request(path(blob), blob_resource: Storage.Blob, redirect: [:bad_url]),
          502
        )
      end)

    assert log =~ inspect(blob.id)
    assert log =~ "BadUrlService.url/3 must return"
    refute log =~ "returned-signature"
    refute log =~ "bad.storage.test"

    ctx = Context.new([], service: :bad_url)

    assert {:error, %ArgumentError{} = error} =
             AshStorage.Pipeline.Service.url(BadUrlService, "k", ctx, %UrlOptions{})

    refute Exception.message(error) =~ "returned-signature"
    refute inspect(error) =~ "bad.storage.test"
  end

  test "init/1 refuses a name the blob resource does not declare" do
    assert_raise ArgumentError, ~r/`:redirect` names \[:nope\], which .* does not declare/, fn ->
      Blobs.init(blob_resource: Storage.Blob, redirect: [:test, :nope])
    end

    for redirect <- [:test, "test", ["test"]] do
      assert_raise ArgumentError, ~r/invalid `:redirect`/, fn ->
        Blobs.init(blob_resource: Storage.Blob, redirect: redirect)
      end
    end

    assert %{redirect: []} = Blobs.init(blob_resource: Storage.Blob)
  end
end
