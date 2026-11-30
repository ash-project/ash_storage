defmodule AshStorage.DependentTest do
  use ExUnit.Case, async: false

  alias AshStorage.Operations

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered? true
    end
  end

  # A host whose destroy only marks the record
  defmodule SoftPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.DependentTest.Domain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service({AshStorage.Service.Test, []})
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.Test.PolymorphicAttachment)

      has_one_attached(:cover)
      has_many_attached(:docs, dependent: :detach)
    end

    attributes do
      uuid_primary_key :id
      attribute :archived?, :boolean, default: false, public?: true
    end

    actions do
      defaults [:read, create: []]

      destroy :archive do
        soft? true
        change set_attribute(:archived?, true)
      end
    end
  end

  setup do
    AshStorage.Service.Test.reset!()
    :ok
  end

  defp create_post!(title \\ "test post") do
    AshStorage.Test.Post
    |> Ash.Changeset.for_create(:create, %{title: title})
    |> Ash.create!()
  end

  describe "dependent: :purge (cover_image)" do
    test "destroying record purges attachment, blob, and file" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        Operations.attach(post, :cover_image, "image data", filename: "photo.jpg")

      assert AshStorage.Service.Test.exists?(blob.key)

      Ash.destroy!(post)

      refute AshStorage.Service.Test.exists?(blob.key)
    end

    test "destroying record removes the blob's variants and their files" do
      post =
        AshStorage.Test.VariantPost
        |> Ash.Changeset.for_create(:create, %{title: "variants"})
        |> Ash.create!()

      {:ok, _} =
        Operations.attach(post, :document, "hello", filename: "a.txt", content_type: "text/plain")

      Ash.destroy!(post)

      assert AshStorage.Service.Test.list_keys() == []
    end

    test "destroying record keeps a blob another record uses" do
      post = create_post!()
      other = create_post!("other")

      {:ok, %{blob: blob}} =
        Operations.attach(post, :cover_image, "image data", filename: "photo.jpg")

      other
      |> Ash.Changeset.for_update(:attach_blob, %{cover_image_blob_id: blob.id})
      |> Ash.update!()

      Ash.destroy!(post)

      assert {:ok, _} = Ash.get(AshStorage.Test.Blob, blob.id)
      assert AshStorage.Service.Test.exists?(blob.key)
    end

    test "destroying record with no attachments succeeds" do
      post = create_post!()
      Ash.destroy!(post)
    end
  end

  describe "dependent: :detach (documents)" do
    test "destroying record detaches but keeps blobs and files" do
      post = create_post!()

      {:ok, %{blob: blob1}} =
        Operations.attach(post, :documents, "doc one", filename: "d1.txt")

      {:ok, %{blob: blob2}} =
        Operations.attach(post, :documents, "doc two", filename: "d2.txt")

      assert AshStorage.Service.Test.exists?(blob1.key)
      assert AshStorage.Service.Test.exists?(blob2.key)

      Ash.destroy!(post)

      # Files still in storage
      assert AshStorage.Service.Test.exists?(blob1.key)
      assert AshStorage.Service.Test.exists?(blob2.key)
    end
  end

  describe "soft destroy" do
    test "a soft destroy leaves the attachments, blobs and files in place" do
      post = Ash.create!(SoftPost, %{})

      {:ok, %{blob: cover}} = Operations.attach(post, :cover, "cover", filename: "c.txt")
      {:ok, %{blob: doc}} = Operations.attach(post, :docs, "doc", filename: "d.txt")

      assert :ok = Ash.destroy(post, action: :archive)

      assert %{archived?: true} = Ash.get!(SoftPost, post.id)

      attachments =
        AshStorage.Test.PolymorphicAttachment
        |> Ash.read!()
        |> Enum.filter(&(&1.record_id == post.id))

      assert attachments |> Enum.map(& &1.blob_id) |> Enum.sort() == Enum.sort([cover.id, doc.id])

      for blob <- [cover, doc] do
        assert {:ok, _} = Ash.get(AshStorage.Test.Blob, blob.id)
        assert AshStorage.Service.Test.exists?(blob.key)
      end
    end
  end
end
