defmodule AshStorage.VariantUrlsTest do
  # `<name>_<variant>_url` and `<name>_<variant>_urls`: the variant route's
  # URL where the attachment's URLs point at the application, the service's
  # URL of a ready variant where they point at the service, and never a
  # variant generated, claimed or written by the read
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [signing_secret: 0]

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Token

  # Accepts images only
  defmodule ImageVariant do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(content_type), do: String.starts_with?(content_type, "image/")

    @impl true
    def transform(source, dest, _opts) do
      File.cp!(source, dest)
      {:ok, %{}}
    end
  end

  defmodule NoUrl do
    @moduledoc false
    # Stores as `AshStorage.Service.Test` does, and gives no URLs
    use AshStorage.Test.DelegatingService

    @impl true
    def capabilities(_ctx), do: [:logical_checksum, :range, :serve_by_key]
  end

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.VariantUrlsTest.Post,
      base_url: "/blobs",
      app_url_lifetime: {10, :minute},
      services: [no_url: {AshStorage.VariantUrlsTest.NoUrl, []}]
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
      blob_resource AshStorage.VariantUrlsTest.Storage.Blob
      attachment_resource AshStorage.VariantUrlsTest.Storage.Attachment

      has_one_attached :doc do
        serve_through :app
        variant :upper, AshStorage.Test.UppercaseVariant
        variant :eager, AshStorage.Test.UppercaseVariant, generate: :eager
        variant :image, AshStorage.VariantUrlsTest.ImageVariant
      end

      has_many_attached :docs do
        serve_through :app
        variant :image, AshStorage.VariantUrlsTest.ImageVariant
      end

      has_one_attached :stored do
        variant :upper, AshStorage.Test.UppercaseVariant, generate: :eager
      end

      has_many_attached :stored_many do
        variant :upper, AshStorage.Test.UppercaseVariant, generate: :eager
      end

      # no URLs from the service: through the application, by the
      # blob resource's `base_url`
      has_one_attached :no_url do
        service :no_url
        variant :upper, AshStorage.Test.UppercaseVariant, generate: :eager
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  # Accepts text only, by a `String` function on the content type
  defmodule TextVariant do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(content_type), do: String.starts_with?(content_type, "text/")

    @impl true
    def transform(source, dest, _opts) do
      File.cp!(source, dest)
      {:ok, %{}}
    end
  end

  # A blob resource whose content type no reader that authorizes may read
  defmodule HiddenTypeBlob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshStorage.BlobResource]

    ets do
      private? true
    end

    blob do
      signing_secret "ash-storage-test-signing-secret-0123456789"
      base_url "/blobs"
    end

    services do
      service :test, {AshStorage.Service.Test, []}
    end

    policies do
      policy always() do
        authorize_if always()
      end
    end

    field_policies do
      field_policy :content_type do
        forbid_if always()
      end

      field_policy :* do
        authorize_if always()
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule HiddenTypeAttachment do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage.AttachmentResource]

    ets do
      private? true
    end

    attachment do
      blob_resource AshStorage.VariantUrlsTest.HiddenTypeBlob
      belongs_to_resource :post, AshStorage.VariantUrlsTest.HiddenTypePost
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule HiddenTypePost do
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
      blob_resource AshStorage.VariantUrlsTest.HiddenTypeBlob
      attachment_resource AshStorage.VariantUrlsTest.HiddenTypeAttachment

      has_one_attached :doc do
        variant :text, AshStorage.VariantUrlsTest.TextVariant
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  alias Storage.Blob

  defp attach!(post, name, content_type \\ "text/plain") do
    {:ok, %{blob: blob}} =
      Operations.attach(post, name, "hello", filename: "h.txt", content_type: content_type)

    blob
  end

  # The claims of a variant route URL under `/blobs`, verified
  defp route_claims!(url) do
    assert ["", "blobs", token, _name] = String.split(url, "/")
    assert {:ok, claims} = Token.verify(token, signing_secret(), purpose: :serve_blob)
    claims
  end

  defp rows do
    Blob
    |> Ash.read!(action: :read_blobs, authorize?: false)
    |> Enum.map(&{&1.id, &1.variant_status, &1.updated_at})
    |> Enum.sort()
  end

  defp variant_row(source, name) do
    Blob
    |> Ash.Query.filter(variant_of_blob_id == ^source.id and variant_name == ^name)
    |> Ash.read_one!(action: :read_blobs, authorize?: false)
  end

  describe "where the URLs point at the application" do
    test "a variant generated on demand has the route's URL, and nothing is written" do
      post = Ash.create!(Post, %{})
      blob = attach!(post, :doc)
      before = rows()

      post = Ash.load!(post, [:doc_upper_url])

      claims = route_claims!(post.doc_upper_url)
      assert claims["b"] == to_string(blob.id)
      assert claims["m"] == inspect(Blob)
      assert {claims["r"], claims["a"], claims["v"]} == {inspect(Post), "doc", "upper"}
      # the blob resource's `app_url_lifetime`
      assert claims["e"] - claims["i"] == 600

      assert rows() == before
      assert variant_row(blob, "upper") == nil
    end

    test "any mode has the route's URL, whatever the variant's row says" do
      post = Ash.create!(Post, %{})
      blob = attach!(post, :doc)
      row = variant_row(blob, "eager")
      assert row.variant_status == :ready

      url = Ash.load!(post, :doc_eager_url).doc_eager_url
      assert route_claims!(url)["v"] == "eager"

      # a failed row, and no row, give the same
      Ash.Seed.update!(row, %{variant_status: :failed})
      assert Ash.load!(post, :doc_eager_url, reuse_values?: false).doc_eager_url == url

      Ash.destroy!(row, action: :destroy_blob, authorize?: false)
      assert Ash.load!(post, :doc_eager_url, reuse_values?: false).doc_eager_url == url
      assert variant_row(blob, "eager") == nil
    end

    test "is nil with nothing attached, or a file the variant does not accept" do
      post = Ash.create!(Post, %{})

      assert %{doc_upper_url: nil, doc_image_url: nil} =
               Ash.load!(post, [:doc_upper_url, :doc_image_url])

      attach!(post, :doc)
      post = Ash.load!(post, [:doc_upper_url, :doc_image_url], reuse_values?: false)
      assert is_binary(post.doc_upper_url)
      assert post.doc_image_url == nil
    end

    test "has_many_attached: one URL per file, in the attachment's order, nil for a file not accepted" do
      post = Ash.create!(Post, %{})
      assert Ash.load!(post, :docs_image_urls).docs_image_urls == []

      for type <- ["image/png", "text/plain", "image/jpeg"], do: attach!(post, :docs, type)

      post = Ash.load!(post, [:docs_image_urls, docs: :blob])
      assert length(post.docs_image_urls) == 3

      for {attachment, url} <- Enum.zip(post.docs, post.docs_image_urls) do
        if attachment.blob.content_type == "text/plain",
          do: assert(url == nil),
          else: assert(route_claims!(url)["b"] == to_string(attachment.blob_id))
      end
    end

    test "is nil for a reader who may not read the content type" do
      post = Ash.create!(HiddenTypePost, %{})

      {:ok, _} =
        Operations.attach(post, :doc, "hello", filename: "h.txt", content_type: "text/plain")

      hidden = Ash.load!(post, [:doc_url, :doc_text_url], authorize?: true)
      assert "/blobs/" <> _ = hidden.doc_url
      assert hidden.doc_text_url == nil

      shown = Ash.load!(post, :doc_text_url, authorize?: false)
      assert route_claims!(shown.doc_text_url)["v"] == "text"
    end

    test "a service without `:url` gives an eager variant the route's URL" do
      post = Ash.create!(Post, %{})
      blob = attach!(post, :no_url)
      assert variant_row(blob, "upper").variant_status == :ready

      claims = route_claims!(Ash.load!(post, :no_url_upper_url).no_url_upper_url)
      assert claims["b"] == to_string(blob.id)
      assert {claims["a"], claims["v"]} == {"no_url", "upper"}
    end
  end

  describe "where the URLs point at the service" do
    test "a ready variant has the service's URL of its file" do
      post = Ash.create!(Post, %{})
      blob = attach!(post, :stored)
      row = variant_row(blob, "upper")

      assert Ash.load!(post, :stored_upper_url).stored_upper_url ==
               "http://test.local/storage/#{row.key}"
    end

    test "is nil until the variant is ready, and for a row of another definition" do
      post = Ash.create!(Post, %{})
      blob = attach!(post, :stored)
      row = variant_row(blob, "upper")
      before = rows()

      for status <- [:pending, :processing, :failed, :not_applicable] do
        Ash.Seed.update!(row, %{variant_status: status})
        assert Ash.load!(post, :stored_upper_url, reuse_values?: false).stored_upper_url == nil
      end

      # ready, under a digest the declaration does not have
      refute row.variant_digest == "v1:0000000000000000"

      assert %{variant_status: :ready} =
               blob
               |> variant_row("upper")
               |> Ash.Seed.update!(%{
                 variant_status: :ready,
                 variant_digest: "v1:0000000000000000"
               })

      assert Ash.load!(post, :stored_upper_url, reuse_values?: false).stored_upper_url == nil

      Ash.destroy!(row, action: :destroy_blob, authorize?: false)
      assert Ash.load!(post, :stored_upper_url, reuse_values?: false).stored_upper_url == nil

      # none of these loads wrote a row
      assert Enum.reject(rows(), fn {id, _, _} -> id == row.id end) ==
               Enum.reject(before, fn {id, _, _} -> id == row.id end)
    end

    test "has_many_attached: one URL per file, in the attachment's order, nil for one not ready" do
      post = Ash.create!(Post, %{})
      failed = attach!(post, :stored_many)
      attach!(post, :stored_many)
      Ash.Seed.update!(variant_row(failed, "upper"), %{variant_status: :failed})

      post = Ash.load!(post, [:stored_many_upper_urls, stored_many: :blob])
      assert length(post.stored_many_upper_urls) == 2

      for {attachment, url} <- Enum.zip(post.stored_many, post.stored_many_upper_urls) do
        if attachment.blob_id == failed.id,
          do: assert(url == nil),
          else:
            assert(
              url == "http://test.local/storage/#{variant_row(attachment.blob, "upper").key}"
            )
      end
    end

    test "many records are loaded at once, each with its variant" do
      posts =
        for _ <- 1..3 do
          post = Ash.create!(Post, %{})
          {post, attach!(post, :stored)}
        end

      loaded = Ash.load!(Enum.map(posts, &elem(&1, 0)), :stored_upper_url)

      for {post, {_, blob}} <- Enum.zip(loaded, posts) do
        assert post.stored_upper_url ==
                 "http://test.local/storage/#{variant_row(blob, "upper").key}"
      end
    end
  end
end
