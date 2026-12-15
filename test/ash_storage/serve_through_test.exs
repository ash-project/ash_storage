defmodule AshStorage.ServeThroughTest do
  # Where `<name>_url`, `<name>_urls` and the attachment resource's `url`
  # point, as `serve_through` says, and the URLs of the application that
  # `AshStorage.Plug.Blobs` serves
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [signing_secret: 0]
  import Plug.Test

  alias AshStorage.Operations
  alias AshStorage.Token

  defmodule NoUrl do
    @moduledoc false
    # Stores as `AshStorage.Service.Test` does, and gives no URLs
    use AshStorage.Test.DelegatingService

    @impl true
    def capabilities(_ctx), do: [:logical_checksum, :range, :serve_by_key]
  end

  defmodule Counting do
    @moduledoc false
    # `AshStorage.Service.Test`, telling the test process of each `url/3`
    use AshStorage.Test.DelegatingService

    @impl true
    def url(key, ctx, options) do
      send(self(), {:url, key})
      AshStorage.Service.Test.url(key, ctx, options)
    end
  end

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.ServeThroughTest.Post,
      base_url: "/blobs",
      app_url_lifetime: {10, :minute},
      services: [
        no_url: {AshStorage.ServeThroughTest.NoUrl, []},
        counting: {AshStorage.ServeThroughTest.Counting, []},
        capturing: {AshStorage.Test.ContextCapturingService, []}
      ]
  end

  # A polymorphic attachment resource, whose `url` finds the host by the
  # row's record type
  defmodule PolyStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      base_url: "/blobs",
      hosts: [{"poly_post", AshStorage.ServeThroughTest.PolyPost}]
  end

  defmodule NoBaseUrl do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.ServeThroughTest.Plain,
      services: [no_url: {AshStorage.ServeThroughTest.NoUrl, []}]
  end

  defmodule NoSecret do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.ServeThroughTest.Unsigned,
      base_url: "/blobs",
      signing_secret: nil
  end

  defmodule TenantStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.ServeThroughTest.TenantPost,
      base_url: "/blobs",
      multitenancy: :context
  end

  # The section serves through the application; `:receipt` and `:scans`
  # through the service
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
      blob_resource AshStorage.ServeThroughTest.Storage.Blob
      attachment_resource AshStorage.ServeThroughTest.Storage.Attachment

      has_one_attached :avatar
      has_many_attached :photos

      has_one_attached :receipt do
        serve_through :service
      end

      has_many_attached :scans, serve_through: :service
      has_one_attached :no_url_receipt, serve_through: :service, service: :no_url
      has_one_attached :counted, serve_through: :service, service: :counting
      has_one_attached :counted_app, service: :counting
      has_one_attached :captured, serve_through: :service, service: :capturing
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  defmodule PolyPost do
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
      blob_resource AshStorage.ServeThroughTest.PolyStorage.Blob
      attachment_resource AshStorage.ServeThroughTest.PolyStorage.Attachment

      has_one_attached :document
      has_one_attached :export, serve_through: :service
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  # The section's default, `:service`; `:card` through the application
  defmodule Plain do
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
      blob_resource AshStorage.ServeThroughTest.NoBaseUrl.Blob
      attachment_resource AshStorage.ServeThroughTest.NoBaseUrl.Attachment

      has_one_attached :document
      has_one_attached :no_url_document, service: :no_url
      has_one_attached :card, serve_through: :app
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  defmodule Unsigned do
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
      blob_resource AshStorage.ServeThroughTest.NoSecret.Blob
      attachment_resource AshStorage.ServeThroughTest.NoSecret.Attachment

      has_one_attached :document
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  defmodule TenantPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    multitenancy do
      strategy :context
    end

    storage do
      service :test
      serve_through :app
      blob_resource AshStorage.ServeThroughTest.TenantStorage.Blob
      attachment_resource AshStorage.ServeThroughTest.TenantStorage.Attachment

      has_one_attached :document
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  defp create!(resource, opts \\ []) do
    resource
    |> Ash.Changeset.for_create(:create, %{}, opts)
    |> Ash.create!()
  end

  defp attach!(record, name, data \\ "data", opts \\ []) do
    {:ok, %{blob: blob}} =
      Operations.attach(
        record,
        name,
        data,
        [filename: "report.pdf", content_type: "application/pdf"] ++ opts
      )

    blob
  end

  # The claims of an application URL under `/blobs`, verified
  defp app_claims!(url) do
    assert ["", "blobs", token, "report.pdf"] = String.split(url, "/")
    assert {:ok, claims} = Token.verify(token, signing_secret(), purpose: :serve_blob)
    claims
  end

  defp service_url(blob), do: "http://test.local/storage/#{blob.key}"

  describe "`:app`" do
    test "gives the application URL, though the service makes URLs" do
      post = create!(Post)
      blob = attach!(post, :avatar)

      post = Ash.load!(post, [:avatar_url, avatar: [:url]])

      for url <- [post.avatar_url, post.avatar.url] do
        claims = app_claims!(url)
        assert claims["b"] == to_string(blob.id)
        assert claims["m"] == inspect(Storage.Blob)
        refute Map.has_key?(claims, "d")
      end
    end

    test "gives application URLs for each file of a has_many attachment" do
      post = create!(Post)
      blobs = for _ <- 1..2, do: attach!(post, :photos)

      post = Ash.load!(post, [:photos_urls, photos: [:url]])

      ids = Enum.sort(Enum.map(blobs, &to_string(&1.id)))

      for urls <- [post.photos_urls, Enum.map(post.photos, & &1.url)] do
        assert urls |> Enum.map(&app_claims!(&1)["b"]) |> Enum.sort() == ids
      end
    end

    test "gives URLs that live the blob resource's `app_url_lifetime`" do
      post = create!(Post)
      attach!(post, :avatar)

      claims = app_claims!(Ash.load!(post, :avatar_url).avatar_url)
      assert claims["e"] - claims["i"] == 600
    end

    test "gives a URL that `AshStorage.Plug.Blobs` serves" do
      post = create!(Post)
      attach!(post, :avatar, "the file")

      "/blobs" <> path = Ash.load!(post, :avatar_url).avatar_url
      opts = AshStorage.Plug.Blobs.init(blob_resource: Storage.Blob)
      conn = AshStorage.Plug.Blobs.call(conn(:get, path), opts)

      assert conn.status == 200
      assert conn.resp_body == "the file"
    end

    test "carries the row's tenant" do
      post = create!(TenantPost, tenant: "org_a")
      attach!(post, :document, "data", tenant: "org_a")

      post = Ash.load!(post, [:document_url, document: [:url]], tenant: "org_a")

      for url <- [post.document_url, post.document.url] do
        assert app_claims!(url)["n"] == "org_a"
      end
    end

    test "on an attachment overrides the section's `:service`" do
      plain = create!(Plain)
      attach!(plain, :card)

      assert {:error, error} = Ash.load(plain, :card_url)
      assert Exception.message(error) =~ "missing_base_url"

      post = create!(Post)
      attach!(post, :avatar)
      assert "/blobs/" <> _ = Ash.load!(post, :avatar_url).avatar_url
    end

    test "signs without resolving the blob's service, where `:service` fails" do
      post = create!(Post)
      blob = attach!(post, :avatar)
      receipt = attach!(post, :receipt)

      for b <- [blob, receipt], do: Ash.Seed.update!(b, %{service_name: "removed"})

      post = Ash.load!(post, [:avatar_url, avatar: [:url]])

      for url <- [post.avatar_url, post.avatar.url] do
        assert app_claims!(url)["b"] == to_string(blob.id)
      end

      assert {:error, error} = Ash.load(post, :receipt_url)
      assert Exception.message(error) =~ "removed"
    end

    test "on a polymorphic attachment resource follows the host of the row's record type" do
      post = create!(PolyPost)
      document = attach!(post, :document)
      export = attach!(post, :export)

      post = Ash.load!(post, [:document_url, :export_url, document: [:url], export: [:url]])

      for url <- [post.document_url, post.document.url] do
        assert app_claims!(url)["b"] == to_string(document.id)
      end

      assert post.export_url == service_url(export)
      assert post.export.url == service_url(export)
    end

    test "without a `signing_secret` fails the calculation" do
      record = create!(Unsigned)
      attach!(record, :document)

      for load <- [:document_url, document: [:url]] do
        assert {:error, error} = Ash.load(record, load, reuse_values?: false)
        assert Exception.message(error) =~ "missing_signing_secret"
      end
    end
  end

  describe "`:service`" do
    test "on an attachment overrides the section's `:app`" do
      post = create!(Post)
      blob = attach!(post, :receipt)
      scans = for _ <- 1..2, do: attach!(post, :scans)

      post = Ash.load!(post, [:receipt_url, :scans_urls, receipt: [:url], scans: [:url]])

      assert post.receipt_url == service_url(blob)
      assert post.receipt.url == service_url(blob)
      assert Enum.sort(post.scans_urls) == Enum.sort(Enum.map(scans, &service_url/1))
      assert Enum.sort(Enum.map(post.scans, & &1.url)) == Enum.sort(post.scans_urls)
    end

    test "or nothing gives the service's URL when the service grants `:url`" do
      plain = create!(Plain)
      blob = attach!(plain, :document)

      plain = Ash.load!(plain, [:document_url, document: [:url]])

      assert plain.document_url == service_url(blob)
      assert plain.document.url == service_url(blob)
    end

    test "gives the application URL for a service without `:url` and a `base_url`" do
      post = create!(Post)
      blob = attach!(post, :no_url_receipt)

      post = Ash.load!(post, [:no_url_receipt_url, no_url_receipt: [:url]])

      for url <- [post.no_url_receipt_url, post.no_url_receipt.url] do
        claims = app_claims!(url)
        assert claims["b"] == to_string(blob.id)
        refute Map.has_key?(claims, "d")
        assert claims["e"] - claims["i"] == 600
      end
    end

    test "hands the service the host and the attachment at `url/3`" do
      post = create!(Post)
      blob = attach!(post, :captured)

      for load <- [:captured_url, captured: [:url]] do
        Process.delete({AshStorage.Test.ContextCapturingService, :url, blob.key})
        Ash.load!(post, load, reuse_values?: false)

        ctx = AshStorage.Test.ContextCapturingService.captured_url_context(blob.key)
        assert ctx.resource == Post
        assert ctx.attachment.name == :captured
      end
    end

    test "fails for a service without `:url` and no `base_url`, as before" do
      plain = create!(Plain)
      attach!(plain, :no_url_document)

      for load <- [:no_url_document_url, no_url_document: [:url]] do
        assert {:error, error} = Ash.load(plain, load, reuse_values?: false)
        assert Exception.message(error) =~ "does not support :url"
      end
    end
  end

  describe "the attachment resource's `url` of a row that no attachment declares" do
    test "is `nil` under a section of `:app`" do
      post = create!(Post)
      attach!(post, :avatar)
      [row] = Ash.read!(Storage.Attachment)
      Ash.Seed.update!(row, %{name: "removed"})

      assert [%{url: nil}] = Ash.read!(Storage.Attachment, load: [:url])
    end

    test "is `nil` on a service without `:url`, with a `base_url`" do
      post = create!(Post)
      attach!(post, :no_url_receipt)
      [row] = Ash.read!(Storage.Attachment)
      Ash.Seed.update!(row, %{name: "removed"})

      assert [%{url: nil}] = Ash.read!(Storage.Attachment, load: [:url])
    end

    test "is `nil` for a record type no host lists" do
      post = create!(PolyPost)
      attach!(post, :document)
      [row] = Ash.read!(PolyStorage.Attachment)
      Ash.Seed.update!(row, %{record_type: "renamed_post"})

      assert [%{url: nil}] = Ash.read!(PolyStorage.Attachment, load: [:url])
    end
  end

  describe "loading for many records" do
    test "asks the service once per record for its URLs, and never for application URLs" do
      posts =
        for _ <- 1..3 do
          post = create!(Post)
          attach!(post, :counted)
          attach!(post, :counted_app)
          post
        end

      loaded = Ash.load!(posts, [:counted_url])
      assert Enum.all?(loaded, &String.starts_with?(&1.counted_url, "http://test.local/"))

      for _ <- 1..3, do: assert_received({:url, _})
      refute_received {:url, _}

      loaded = Ash.load!(posts, [:counted_app_url])
      assert Enum.all?(loaded, &String.starts_with?(&1.counted_app_url, "/blobs/"))
      refute_received {:url, _}
    end
  end
end
