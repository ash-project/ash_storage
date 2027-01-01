defmodule AshStorage.PurgeTest do
  use AshStorage.StorageCase, async: false

  import ExUnit.CaptureLog

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.{Blob, Post}

  test "a variant that another record has attached is kept" do
    post = Ash.create!(AshStorage.Test.Matrix.Plain.Post, %{slug: "source"})
    other = Ash.create!(AshStorage.Test.Matrix.Plain.Post, %{slug: "other"})

    {:ok, %{blob: source}} =
      Operations.attach(post, :doc, "shout", filename: "a.txt", content_type: "text/plain")

    [variant] = Ash.load!(source, :variants).variants

    Ash.Seed.seed!(AshStorage.Test.PolymorphicAttachment, %{
      name: "plain",
      record_type: AshStorage.Info.record_type(AshStorage.Test.Matrix.Plain.Post),
      record_id: other.id,
      blob_id: variant.id
    })

    assert {:ok, [_]} = Operations.purge(post, :doc)

    assert {:error, _} = Ash.get(Blob, source.id)
    refute Store.exists?(source.key)
    assert {:ok, _} = Ash.get(Blob, variant.id)
    assert Store.exists?(variant.key)
  end

  test "an attachment row whose blob is gone can still be detached and purged" do
    post = Ash.create!(Post, %{title: "orphans"})
    {:ok, %{blob: one}} = Operations.attach(post, :documents, "1", filename: "1.txt")
    {:ok, %{blob: two}} = Operations.attach(post, :documents, "2", filename: "2.txt")
    Ash.destroy!(one, action: :destroy_blob)
    Ash.destroy!(two, action: :destroy_blob)

    assert {:ok, [_]} = Operations.detach(post, :documents, blob_id: one.id)
    assert {:ok, [_]} = Operations.purge(post, :documents, blob_id: two.id)
    assert Ash.load!(post, :documents).documents == []
  end

  test "the returned record carries the purged attachments and nothing private" do
    post = Ash.create!(Post, %{title: "meta"})
    {:ok, %{attachment: attachment}} = Operations.attach(post, :cover_image, "x", filename: "x")

    record =
      post
      |> Ash.Changeset.for_update(:purge_cover_image, %{})
      |> Ash.update!()

    assert [%{id: id}] = record.__metadata__[:cover_image_purged]
    assert id == attachment.id
    refute Map.has_key?(record.__metadata__, :__ash_storage_marked__)
  end

  test "the returned record carries the detached attachments" do
    post = Ash.create!(Post, %{title: "meta"})

    {:ok, %{attachment: attachment, blob: blob}} =
      Operations.attach(post, :documents, "x", filename: "x")

    record =
      post
      |> Ash.Changeset.for_update(:detach_documents, %{blob_id: blob.id})
      |> Ash.update!()

    assert [%{id: id}] = record.__metadata__[:documents_detached]
    assert id == attachment.id
  end

  # The `:failing_delete` service returns an error from `delete/2`
  describe "a service that refuses the delete" do
    test "purge/3 returns, removes the other blobs, and leaves the refused one marked" do
      post = Ash.create!(Post, %{title: "refused"})
      {:ok, %{blob: refused}} = Operations.attach(post, :documents, "1", filename: "1.txt")
      {:ok, %{blob: other}} = Operations.attach(post, :documents, "2", filename: "2.txt")
      Ash.Seed.update!(refused, %{service_name: "failing_delete"})

      log =
        capture_log(fn ->
          assert {:ok, purged} = Operations.purge(post, :documents, all: true)

          assert purged |> Enum.map(& &1.blob_id) |> Enum.sort() ==
                   Enum.sort([refused.id, other.id])
        end)

      assert log =~ "could not purge the blob #{inspect(refused.id)}"
      refute log =~ "could not purge the blob #{inspect(other.id)}"

      assert Ash.load!(post, :documents).documents == []
      assert Ash.get!(Blob, refused.id).state == :purging
      assert Store.exists?(refused.key)
      assert {:error, _} = Ash.get(Blob, other.id)
      refute Store.exists?(other.key)
    end

    test "the destroy of a host with `dependent: :purge` succeeds and leaves the blob marked" do
      post = Ash.create!(Post, %{title: "refused"})
      {:ok, %{blob: blob}} = Operations.attach(post, :cover_image, "x", filename: "x.txt")
      Ash.Seed.update!(blob, %{service_name: "failing_delete"})

      log = capture_log(fn -> assert :ok = Ash.destroy(post) end)

      assert log =~ "could not purge the blob #{inspect(blob.id)}"
      assert {:error, _} = Ash.get(Post, post.id)
      assert Ash.get!(Blob, blob.id).state == :purging
      assert Store.exists?(blob.key)
    end

    test "purge_marked/2 leaves a blob marked whose variant's file is refused" do
      post = Ash.create!(AshStorage.Test.Matrix.Plain.Post, %{slug: "refused"})

      {:ok, %{blob: source}} =
        Operations.attach(post, :doc, "shout", filename: "a.txt", content_type: "text/plain")

      [variant] = Ash.load!(source, :variants).variants
      {:ok, [_]} = Operations.detach(post, :doc)
      Ash.Seed.update!(source, %{state: :purging})
      variant = Ash.Seed.update!(variant, %{service_name: "failing_delete"})

      log =
        capture_log(fn ->
          assert {:ok, %{purged: 0, restored: 0, errors: [{id, _reason}]}} =
                   Operations.purge_marked(Blob)

          assert id == source.id
        end)

      assert log =~ "could not purge the blob #{inspect(source.id)}"
      assert log =~ variant.key

      assert Ash.get!(Blob, source.id).state == :purging

      for blob <- [source, variant] do
        assert {:ok, _} = Ash.get(Blob, blob.id)
        assert Store.exists?(blob.key)
      end
    end
  end

  # `Post` attaches through `Attachment`, `ConfigurablePost` through
  # `PolymorphicAttachment`, both over `Blob`
  describe "a blob attached through two attachment resources" do
    setup do
      post = Ash.create!(Post, %{title: "one"})
      other = Ash.create!(AshStorage.Test.ConfigurablePost, %{title: "two"})
      {:ok, %{blob: blob}} = Operations.attach(post, :cover_image, "shared", filename: "s")

      Ash.Seed.seed!(AshStorage.Test.PolymorphicAttachment, %{
        name: "avatar",
        record_type: AshStorage.Info.record_type(AshStorage.Test.ConfigurablePost),
        record_id: other.id,
        blob_id: blob.id,
        single: true
      })

      %{post: post, other: other, blob: blob}
    end

    test "is kept by a purge at one host and removed with its last attachment",
         %{post: post, other: other, blob: blob} do
      assert {:ok, [_]} = Operations.purge(post, :cover_image)
      assert {:ok, _} = Ash.get(Blob, blob.id)
      assert Store.exists?(blob.key)

      assert {:ok, [_]} = Operations.purge(other, :avatar)
      assert {:error, _} = Ash.get(Blob, blob.id)
      refute Store.exists?(blob.key)
    end

    test "is kept by a replacement", %{post: post, blob: blob} do
      assert {:ok, _} = Operations.attach(post, :cover_image, "new", filename: "n")
      assert {:ok, _} = Ash.get(Blob, blob.id)
      assert Store.exists?(blob.key)
    end

    test "is kept by a host destroy", %{post: post, blob: blob} do
      assert :ok = Ash.destroy(post)
      assert {:ok, _} = Ash.get(Blob, blob.id)
      assert Store.exists?(blob.key)
    end
  end
end
