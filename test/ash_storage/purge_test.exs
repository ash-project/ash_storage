defmodule AshStorage.PurgeTest do
  use AshStorage.StorageCase, async: false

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
    refute Map.has_key?(record.__metadata__, :__ash_storage_deletions__)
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
end
