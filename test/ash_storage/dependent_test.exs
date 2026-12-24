defmodule AshStorage.DependentTest do
  use AshStorage.StorageCase, async: false

  require Ash.Query

  alias AshStorage.Operations

  # A polymorphic attachment resource for the hosts of this file
  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [
        {"soft_post", AshStorage.DependentTest.SoftPost}
      ]
  end

  # A host whose destroy only marks the record
  defmodule SoftPost do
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
      attachment_resource(AshStorage.DependentTest.Storage.Attachment)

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

  defp create_post!(title \\ "test post") do
    AshStorage.Test.Post
    |> Ash.Changeset.for_create(:create, %{title: title})
    |> Ash.create!()
  end

  describe "dependent: :purge (cover_image)" do
    test "destroying record with no attachments succeeds" do
      post = create_post!()

      assert :ok = Ash.destroy(post)
      assert {:error, _} = Ash.get(AshStorage.Test.Post, post.id)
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

      # The attachment rows are gone; the blobs and files stay
      blob_ids = [blob1.id, blob2.id]

      assert [] =
               AshStorage.Test.Attachment
               |> Ash.Query.filter(blob_id in ^blob_ids)
               |> Ash.read!()

      for blob <- [blob1, blob2] do
        assert {:ok, _} = Ash.get(AshStorage.Test.Blob, blob.id)
        assert AshStorage.Service.Test.exists?(blob.key)
      end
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
        __MODULE__.Storage.Attachment
        |> Ash.read!()
        |> Enum.filter(&(&1.record_id == post.id))

      assert attachments |> Enum.map(& &1.blob_id) |> Enum.sort() == Enum.sort([cover.id, doc.id])

      for blob <- [cover, doc] do
        assert {:ok, _} = Ash.get(AshStorage.Test.Blob, blob.id)
        assert AshStorage.Service.Test.exists?(blob.key)
      end
    end
  end

  describe "without transactions" do
    # ETS has no transactions: the attachments are unlinked before the
    # record's delete, so a destroy that fails after that leaves the record
    # without them, and the blob marked for purge with its file, since the
    # purge runs only when the destroy succeeds. `purge_marked/2` collects it.
    test "a destroy that fails after the unlink leaves the record without its attachments" do
      post = Ash.create!(AshStorage.Test.Post, %{title: "kept"})
      {:ok, %{blob: blob}} = Operations.attach(post, :cover_image, "cover", filename: "c.txt")

      assert {:error, _} =
               post
               |> Ash.Changeset.for_destroy(:destroy)
               |> Ash.Changeset.before_action(&Ash.Changeset.add_error(&1, "a later hook failed"))
               |> Ash.destroy()

      assert {:ok, post} = Ash.get(AshStorage.Test.Post, post.id)
      assert Ash.load!(post, :cover_image).cover_image == nil
      assert Ash.get!(AshStorage.Test.Blob, blob.id).state == :purging
      assert AshStorage.Service.Test.exists?(blob.key)

      assert {:ok, %{purged: 1}} = Operations.purge_marked(AshStorage.Test.Blob)
    end
  end
end
