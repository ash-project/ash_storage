defmodule AshStorage.KeyTypesTest do
  # Keys of other types than UUID: a blob resource keyed by a string or an
  # integer (#84), polymorphic hosts keyed by an integer (#131) or a slug, and
  # the compile errors for keys that cannot work
  use AshStorage.StorageCase, async: false

  require Ash.Query

  import AshStorage.Test.Helpers, only: [direct_upload!: 3, signed_id: 3]

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store

  # #84: blob resources keyed by a string named `:code` and by an integer
  # named `:id`, each with a host
  defmodule StringBlob.Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob_key: {:code, :string},
      host: AshStorage.KeyTypesTest.StringBlob.Post
  end

  defmodule IntegerBlob.Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob_key: :integer,
      host: AshStorage.KeyTypesTest.IntegerBlob.Post
  end

  defmodule StringBlob.Post do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:test)
      blob_resource(AshStorage.KeyTypesTest.StringBlob.Storage.Blob)
      attachment_resource(AshStorage.KeyTypesTest.StringBlob.Storage.Attachment)

      has_one_attached :cover do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end

      has_many_attached(:docs)
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]

      update :update_cover_blob do
        require_atomic? false
        argument :cover_blob_id, :string, allow_nil?: true
        change attach_blob(:cover, argument: :cover_blob_id)
      end
    end
  end

  defmodule IntegerBlob.Post do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:test)
      blob_resource(AshStorage.KeyTypesTest.IntegerBlob.Storage.Blob)
      attachment_resource(AshStorage.KeyTypesTest.IntegerBlob.Storage.Attachment)

      has_one_attached :cover do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end

      has_many_attached(:docs)
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]

      update :update_cover_blob do
        require_atomic? false
        argument :cover_blob_id, :string, allow_nil?: true
        change attach_blob(:cover, argument: :cover_blob_id)
      end
    end
  end

  # Polymorphic hosts keyed by an integer and by a slug
  defmodule Poly do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [
        {"int_post", AshStorage.KeyTypesTest.IntPost},
        {"slug_post", AshStorage.KeyTypesTest.SlugPost},
        {"decimal_post", AshStorage.KeyTypesTest.DecimalPost}
      ]
  end

  defmodule IntPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:test)
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.KeyTypesTest.Poly.Attachment)

      has_one_attached(:doc)
      has_many_attached(:files)
    end

    attributes do
      attribute :id, :integer, primary_key?: true, allow_nil?: false, public?: true
    end

    aggregates do
      count :files_count, :files
    end

    actions do
      defaults [:read, :destroy, create: :*]
    end
  end

  defmodule SlugPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:test)
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.KeyTypesTest.Poly.Attachment)

      has_one_attached(:doc)
      has_many_attached(:files)
    end

    attributes do
      attribute :slug, :string, primary_key?: true, allow_nil?: false, public?: true
    end

    aggregates do
      count :files_count, :files
    end

    actions do
      defaults [:read, :destroy, create: :*]
    end
  end

  # A polymorphic attachment resource whose rows may be read only through the
  # host's relationship, which joins on no attribute
  defmodule GuardedAttachment do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshStorage.AttachmentResource]

    ets do
      private? true
    end

    attachment do
      blob_resource(AshStorage.Test.Blob)
      host "guarded_post", AshStorage.KeyTypesTest.GuardedPost
    end

    policies do
      bypass AshStorage.Checks.AshStorageInteraction do
        authorize_if always()
      end

      policy action_type(:read) do
        authorize_if accessing_from(AshStorage.KeyTypesTest.GuardedPost, :doc)
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule GuardedPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:test)
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.KeyTypesTest.GuardedAttachment)

      has_one_attached(:doc)
    end

    attributes do
      attribute :id, :integer, primary_key?: true, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: :*]
    end
  end

  # Attachment resources with `belongs_to_resource` for hosts compiled in the
  # tests below
  defmodule IntegerKeyed do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      host: AshStorage.KeyTypesTest.IntegerKeyed.Post
  end

  defmodule SlugKeyed do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      host: AshStorage.KeyTypesTest.SlugKeyed.Post
  end

  alias __MODULE__.{IntPost, SlugPost}

  describe "a blob resource keyed by" do
    for kind <- ["StringBlob", "IntegerBlob"] do
      @host Module.concat([__MODULE__, kind, Post])
      @blob Module.concat([__MODULE__, kind, Storage, Blob])
      @attachment Module.concat([__MODULE__, kind, Storage, Attachment])

      test "#{kind}: references to a blob take its type" do
        [key] = Ash.Resource.Info.primary_key(@blob)
        type = Ash.Resource.Info.attribute(@blob, key).type

        for {resource, attribute} <- [
              {@blob, :variant_of_blob_id},
              {@attachment, :blob_id}
            ] do
          assert Ash.Resource.Info.attribute(resource, attribute).type == type
        end

        assert Ash.Resource.Info.action(@host, :purge_docs).arguments
               |> Enum.find(&(&1.name == :blob_id))
               |> Map.fetch!(:type) == type

        for {resource, name, field} <- [
              {@blob, :source_blob, :destination_attribute},
              {@blob, :variants, :source_attribute},
              {@attachment, :blob, :destination_attribute}
            ] do
          assert Ash.Resource.Info.relationship(resource, name) |> Map.fetch!(field) == key
        end
      end

      test "#{kind}: attach, replace, variants" do
        post = Ash.create!(@host, %{})

        {:ok, %{blob: first}} =
          Operations.attach(post, :cover, "one", filename: "1.txt", content_type: "text/plain")

        assert [%{variant_name: "upper"} = variant] = Ash.load!(first, :variants).variants
        assert variant.variant_of_blob_id == key(first)
        assert Ash.load!(variant, :source_blob).source_blob |> key() == key(first)

        {:ok, %{blob: second}} =
          Operations.attach(post, :cover, "two", filename: "2.txt", content_type: "text/plain")

        assert Ash.load!(post, cover: :blob).cover.blob |> key() == key(second)
        assert {:error, _} = Ash.get(@blob, key(first))
        assert {:error, _} = Ash.get(@blob, key(variant))
        refute Store.exists?(first.key)
      end

      test "#{kind}: detach and purge by blob_id" do
        post = Ash.create!(@host, %{})
        {:ok, %{blob: one}} = Operations.attach(post, :docs, "1", filename: "1.txt")
        {:ok, %{blob: two}} = Operations.attach(post, :docs, "2", filename: "2.txt")

        assert {:ok, [%{blob_id: id}]} = Operations.detach(post, :docs, blob_id: key(one))
        assert id == key(one)
        assert Store.exists?(one.key)

        assert {:ok, [_]} = Operations.purge(post, :docs, blob_id: key(two))
        refute Store.exists?(two.key)
        assert Ash.load!(post, :docs).docs == []
      end

      test "#{kind}: a has_one acts on its blob given by its key as text, and on no other" do
        post = Ash.create!(@host, %{})
        {:ok, %{blob: first}} = Operations.attach(post, :cover, "1", filename: "1.txt")
        {:ok, %{blob: second}} = Operations.attach(post, :cover, "2", filename: "2.txt")

        assert {:ok, []} = Operations.purge(post, :cover, blob_id: to_string(key(first)))
        assert Store.exists?(second.key)

        assert {:ok, [_]} = Operations.purge(post, :cover, blob_id: to_string(key(second)))
        refute Store.exists?(second.key)
      end

      test "#{kind}: a direct upload is attached by a signed id for its key" do
        post = Ash.create!(@host, %{})
        blob = direct_upload!(@host, :cover, "direct")

        assert {:ok, updated} =
                 post
                 |> Ash.Changeset.for_update(:update_cover_blob, %{
                   cover_blob_id: signed_id(blob, @host, :cover)
                 })
                 |> Ash.update()

        loaded = Ash.load!(updated, cover: :blob)
        assert key(loaded.cover.blob) == key(blob)
        assert loaded.cover.blob.state == :stored
        assert [%{variant_name: "upper"}] = Ash.load!(loaded.cover.blob, :variants).variants
      end
    end
  end

  describe "the blob_id argument" do
    test "takes a UUID as a string, and refuses a value that is no UUID" do
      post = Ash.create!(AshStorage.Test.Post, %{title: "t"})
      {:ok, %{blob: blob}} = Operations.attach(post, :documents, "1", filename: "1.txt")

      assert {:ok, [_]} = Operations.detach(post, :documents, blob_id: to_string(blob.id))

      assert {:error, %Ash.Error.Invalid{} = error} =
               Operations.detach(post, :documents, blob_id: "no-uuid")

      assert Exception.message(error) =~ "blob_id"
    end
  end

  describe "a polymorphic host keyed by an integer (#131)" do
    test "loads its file and URL, filters, and aggregates" do
      post = Ash.create!(IntPost, %{id: 1})
      other = Ash.create!(IntPost, %{id: 2})
      {:ok, %{blob: blob}} = Operations.attach(post, :doc, "data", filename: "d.txt")
      {:ok, _} = Operations.attach(post, :files, "f", filename: "f.txt")

      loaded = Ash.load!(post, [:doc_url, :files_count, doc: :blob])
      assert loaded.doc.blob.id == blob.id
      assert loaded.doc_url == "http://test.local/storage/#{blob.key}"
      assert loaded.files_count == 1

      assert Ash.load!(other, :doc).doc == nil

      assert [%{id: 1}] = IntPost |> Ash.Query.filter(exists(doc, true)) |> Ash.read!()
      assert [%{id: 1}] = IntPost |> Ash.Query.filter(doc.blob.filename == "d.txt") |> Ash.read!()
    end
  end

  describe "a polymorphic host keyed by a slug" do
    test "loads its file and URL" do
      post = Ash.create!(SlugPost, %{slug: "hello"})
      {:ok, %{blob: blob}} = Operations.attach(post, :doc, "data", filename: "d.txt")

      assert Ash.load!(post, :doc_url).doc_url == "http://test.local/storage/#{blob.key}"
      assert [%{slug: "hello"}] = SlugPost |> Ash.Query.filter(exists(doc, true)) |> Ash.read!()
    end
  end

  describe "a polymorphic attachment resource readable only through the host" do
    test "gives its rows to the host's relationship, and to nobody else" do
      post = Ash.create!(GuardedPost, %{id: 7})
      {:ok, %{blob: blob}} = Operations.attach(post, :doc, "x", filename: "x.txt")
      actor = %{id: "reader"}

      loaded = Ash.load!(post, [:doc_url, doc: :blob], actor: actor, authorize?: true)
      assert loaded.doc.blob_id == blob.id
      assert loaded.doc_url == "http://test.local/storage/#{blob.key}"

      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.read(GuardedAttachment, actor: actor, authorize?: true)

      assert [%{id: 7}] =
               GuardedPost
               |> Ash.Query.filter(exists(doc, true))
               |> Ash.read!(actor: actor, authorize?: true)
    end
  end

  describe "does not compile" do
    test "a blob resource with a composite key" do
      error =
        compile_error("""
        defmodule AshStorage.KeyTypesTest.CompositeBlob do
          use Ash.Resource,
            domain: AshStorage.Test.OpenDomain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshStorage.BlobResource]

          attributes do
            attribute :a, :string, primary_key?: true, allow_nil?: false
            attribute :b, :string, primary_key?: true, allow_nil?: false
          end
        end
        """)

      assert error.message ==
               "AshStorage.KeyTypesTest.CompositeBlob is a blob resource, and AshStorage " <>
                 "refers to a blob by a single primary key attribute, of any name and type. " <>
                 "Its primary key is made of :a, :b.\n"
    end

    test "a blob resource without a primary key" do
      error =
        compile_error("""
        defmodule AshStorage.KeyTypesTest.KeylessBlob do
          use Ash.Resource,
            domain: AshStorage.Test.OpenDomain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshStorage.BlobResource]
        end
        """)

      assert error.path == [:attributes]
      assert error.message =~ "Its primary key is empty."
    end

    test "an attachment resource over a resource with a composite key" do
      error =
        compile_error("""
        defmodule AshStorage.KeyTypesTest.CompositeRows do
          use Ash.Resource,
            domain: AshStorage.Test.OpenDomain,
            data_layer: Ash.DataLayer.Ets

          attributes do
            attribute :a, :string, primary_key?: true, allow_nil?: false
            attribute :b, :string, primary_key?: true, allow_nil?: false
          end
        end

        defmodule AshStorage.KeyTypesTest.CompositeRowsAttachment do
          use Ash.Resource,
            domain: AshStorage.Test.OpenDomain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshStorage.AttachmentResource]

          attachment do
            blob_resource(AshStorage.KeyTypesTest.CompositeRows)
          end

          attributes do
            uuid_primary_key :id
          end
        end
        """)

      assert error.module == AshStorage.KeyTypesTest.CompositeRowsAttachment

      assert error.message =~
               "AshStorage.KeyTypesTest.CompositeRows is a blob resource, and AshStorage " <>
                 "refers to a blob by a single primary key attribute"

      assert error.message =~ "Its primary key is made of :a, :b."
    end

    test "a polymorphic host with a decimal key" do
      error =
        compile_error("""
        defmodule AshStorage.KeyTypesTest.DecimalPost do
          use Ash.Resource,
            domain: AshStorage.Test.OpenDomain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshStorage]

          storage do
            service(:test)
            blob_resource(AshStorage.Test.Blob)
            attachment_resource(AshStorage.KeyTypesTest.Poly.Attachment)
            has_one_attached(:doc)
          end

          attributes do
            attribute :id, :decimal, primary_key?: true, allow_nil?: false
          end
        end
        """)

      assert error.path == [:storage, :attachment_resource]

      assert error.message =~
               "AshStorage.KeyTypesTest.DecimalPost's primary key :id is of type :decimal"

      assert error.message =~ "works for a UUID, an integer or a string key only"
      assert error.message =~ "attribute_type: :decimal"
    end

    test "a host whose key does not match its belongs_to_resource's foreign key" do
      error =
        compile_error("""
        defmodule AshStorage.KeyTypesTest.IntegerKeyed.Post do
          use Ash.Resource,
            domain: AshStorage.Test.OpenDomain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshStorage]

          storage do
            service(:test)
            blob_resource(AshStorage.Test.Blob)
            attachment_resource(AshStorage.KeyTypesTest.IntegerKeyed.Attachment)
            has_one_attached(:cover_image)
          end

          attributes do
            attribute :id, :integer, primary_key?: true, allow_nil?: false
          end
        end
        """)

      assert error.path == [:storage, :attachment_resource]

      assert error.message =~
               "whose foreign key :post_id is of type :uuid, but " <>
                 "AshStorage.KeyTypesTest.IntegerKeyed.Post's primary key :id is of type :integer. " <>
                 "Set `attribute_type: :integer` on that `belongs_to_resource`."
    end

    test "a host keyed by another attribute than :id over a belongs_to_resource" do
      error =
        compile_error("""
        defmodule AshStorage.KeyTypesTest.SlugKeyed.Post do
          use Ash.Resource,
            domain: AshStorage.Test.OpenDomain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshStorage]

          storage do
            service(:test)
            blob_resource(AshStorage.Test.Blob)
            attachment_resource(AshStorage.KeyTypesTest.SlugKeyed.Attachment)
            has_one_attached(:cover_image)
          end

          attributes do
            attribute :slug, :string, primary_key?: true, allow_nil?: false
          end
        end
        """)

      assert error.message =~
               "which points at an attribute named :id, but " <>
                 "AshStorage.KeyTypesTest.SlugKeyed.Post's primary key is :slug"
    end
  end

  defp compile_error(code) do
    assert_raise Spark.Error.DslError, fn ->
      ExUnit.CaptureIO.capture_io(:stderr, fn -> Code.compile_string(code) end)
    end
  end

  # A blob's key, whatever its attribute is named
  defp key(%resource{} = blob) do
    [key] = Ash.Resource.Info.primary_key(resource)
    Map.fetch!(blob, key)
  end
end
