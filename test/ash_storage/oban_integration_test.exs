defmodule AshStorage.ObanIntegrationTest do
  use AshStorage.RepoCase, async: false

  import ExUnit.CaptureLog

  require Ash.Query

  @moduletag :oban

  alias AshStorage.Test.{PgAttachment, PgBlob, PgPost}

  setup do
    AshStorage.Service.Test.reset!()
    :ok
  end

  defp create_post!(title \\ "test post") do
    PgPost
    |> Ash.Changeset.for_create(:create, %{title: title})
    |> Ash.create!()
  end

  # A host on the Disk service, which persists its root on the blob
  defmodule DiskDomain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered? true
    end
  end

  defmodule DiskAttachment do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.ObanIntegrationTest.DiskDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage.AttachmentResource]

    postgres do
      table "storage_attachments"
      repo(AshStorage.TestRepo)
    end

    attachment do
      blob_resource(AshStorage.Test.PgBlob)
      belongs_to_resource(:post, AshStorage.ObanIntegrationTest.DiskPost)
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule DiskPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.ObanIntegrationTest.DiskDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage]

    postgres do
      table "posts"
      repo(AshStorage.TestRepo)
    end

    storage do
      service(
        {AshStorage.Service.Disk,
         root: Path.join(System.tmp_dir!(), "ash_storage_service_opts_test"), base_url: "/files"}
      )

      blob_resource(AshStorage.Test.PgBlob)
      attachment_resource(AshStorage.ObanIntegrationTest.DiskAttachment)
      has_one_attached(:cover_image)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, create: [:title]]
    end
  end

  @disk_root Path.join(System.tmp_dir!(), "ash_storage_service_opts_test")

  describe "service_opts persistence" do
    setup do
      on_exit(fn -> File.rm_rf!(@disk_root) end)
    end

    test "attach persists the service's root on the blob" do
      post = Ash.create!(DiskPost, %{title: "disk"})

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "image data", filename: "photo.jpg")

      assert Ash.get!(PgBlob, blob.id).service_opts == %{"root" => @disk_root}
    end

    test "parsed_service_opts gives the stored root back" do
      post = Ash.create!(DiskPost, %{title: "disk"})

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "image data", filename: "photo.jpg")

      blob = Ash.load!(Ash.get!(PgBlob, blob.id), :parsed_service_opts)
      assert blob.parsed_service_opts == [root: @disk_root]
    end
  end

  describe "attaching from another action's after_action hook" do
    test "attaches inside that action's transaction without a warning" do
      log =
        capture_log(fn ->
          post =
            PgPost
            |> Ash.Changeset.for_create(:create, %{title: "outer"})
            |> Ash.Changeset.after_action(fn _changeset, post ->
              with {:ok, %{record: post}} <-
                     AshStorage.Operations.attach(post, :cover_image, "inner",
                       filename: "inner.bin"
                     ) do
                {:ok, post}
              end
            end)
            |> Ash.create!()

          send(self(), {:post, post})
        end)

      assert_received {:post, post}
      assert log == ""
      assert Ash.load!(post, cover_image: :blob).cover_image.blob.filename == "inner.bin"
    end
  end

  describe "purge_blob action" do
    test "deletes file from storage and destroys blob record" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "image data", filename: "photo.jpg")

      assert AshStorage.Service.Test.exists?(blob.key)

      # Detach the attachment first (as mark_attachments_for_purge would)
      AshStorage.Operations.detach(post, :cover_image)

      # Run the purge_blob action directly
      Ash.destroy!(blob, action: :purge_blob)

      refute AshStorage.Service.Test.exists?(blob.key)
      assert {:error, _} = Ash.get(PgBlob, blob.id)
    end

    test "a bulk purge deletes each file from storage" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "image data", filename: "photo.jpg")

      AshStorage.Operations.detach(post, :cover_image)

      assert %Ash.BulkResult{status: :success} =
               PgBlob
               |> Ash.Query.filter(id == ^blob.id)
               |> Ash.bulk_destroy!(:purge_blob, %{}, strategy: [:atomic, :stream])

      refute AshStorage.Service.Test.exists?(blob.key)
      assert {:error, _} = Ash.get(PgBlob, blob.id)
    end

    test "keeps the file when the blob can't be destroyed" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "image data", filename: "photo.jpg")

      # The attachment still references the blob, so the foreign key rejects the delete
      assert {:error, _} = Ash.destroy(blob, action: :purge_blob)

      assert AshStorage.Service.Test.exists?(blob.key)
      assert {:ok, _} = Ash.get(PgBlob, blob.id)
    end

    test "keeps the blob when its file can't be deleted" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "image data", filename: "photo.jpg")

      AshStorage.Operations.detach(post, :cover_image)

      blob = Ash.Seed.update!(blob, %{service_name: AshStorage.Test.FailingDeleteService})

      assert {:error, error} = Ash.destroy(blob, action: :purge_blob)
      assert Exception.message(error) =~ "delete_failed"

      assert AshStorage.Service.Test.exists?(blob.key)
      assert {:ok, _} = Ash.get(PgBlob, blob.id)
    end
  end

  describe "async dependent purge" do
    test "destroying record marks blobs for purge instead of deleting files" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "image data", filename: "photo.jpg")

      assert AshStorage.Service.Test.exists?(blob.key)

      # PgBlob has AshOban, so destroy should use async path
      Ash.destroy!(post)

      # File should still exist (marked for async purge, not deleted yet)
      assert AshStorage.Service.Test.exists?(blob.key)

      # Blob should still exist but be marked pending_purge
      marked_blob = Ash.get!(PgBlob, blob.id)
      assert marked_blob.pending_purge
    end

    test "executing the purge_blob trigger cleans up marked blobs" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "image data", filename: "photo.jpg")

      Ash.destroy!(post)

      # Blob is marked for purge
      marked_blob = Ash.get!(PgBlob, blob.id)
      assert marked_blob.pending_purge

      # Simulate what the AshOban trigger would do
      Ash.destroy!(marked_blob, action: :purge_blob)

      # Now the file and blob should be gone
      refute AshStorage.Service.Test.exists?(blob.key)
      assert {:error, _} = Ash.get(PgBlob, blob.id)
    end

    test "the destroyed record carries no private metadata" do
      post = create_post!()
      {:ok, _} = AshStorage.Operations.attach(post, :cover_image, "x", filename: "x.bin")

      assert {:ok, destroyed} = Ash.destroy(post, return_destroyed?: true)
      refute Map.has_key?(destroyed.__metadata__, :__ash_storage_deletions__)
    end

    test "does not mark a blob another attachment row references" do
      post = create_post!()
      other = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "shared", filename: "shared.bin")

      Ash.create!(PgAttachment, %{name: "cover_image", post_id: other.id, blob_id: blob.id})

      Ash.destroy!(post)

      refute Ash.get!(PgBlob, blob.id).pending_purge
    end

    test "the purge_blob action removes the blob's variants first" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "hello",
          filename: "hello.txt",
          content_type: "text/plain"
        )

      [variant] = Ash.load!(blob, :variants).variants

      Ash.destroy!(post)
      marked = Ash.get!(PgBlob, blob.id)
      assert marked.pending_purge

      Ash.destroy!(marked, action: :purge_blob)

      assert {:error, _} = Ash.get(PgBlob, variant.id)
      assert {:error, _} = Ash.get(PgBlob, blob.id)
      refute AshStorage.Service.Test.exists?(variant.key)
      refute AshStorage.Service.Test.exists?(blob.key)
    end

    test "detach-dependent attachments still work (documents)" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :documents, "doc data", filename: "doc.txt")

      Ash.destroy!(post)

      # File still exists (detach, not purge)
      assert AshStorage.Service.Test.exists?(blob.key)
      # Blob still exists and is NOT marked for purge
      existing_blob = Ash.get!(PgBlob, blob.id)
      refute existing_blob.pending_purge
    end
  end

  describe "purge action" do
    test "destroys the records and deletes the file" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "image data", filename: "photo.jpg")

      assert {:ok, [_]} = AshStorage.Operations.purge(post, :cover_image)

      refute AshStorage.Service.Test.exists?(blob.key)
      assert {:error, _} = Ash.get(PgBlob, blob.id)
    end

    test "removes the blob's variants with it" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "hello",
          filename: "hello.txt",
          content_type: "text/plain"
        )

      [variant] = Ash.load!(blob, :variants).variants

      assert {:ok, [_]} = AshStorage.Operations.purge(post, :cover_image)

      assert {:error, _} = Ash.get(PgBlob, blob.id)
      assert {:error, _} = Ash.get(PgBlob, variant.id)
      refute AshStorage.Service.Test.exists?(blob.key)
      refute AshStorage.Service.Test.exists?(variant.key)
    end

    test "keeps a blob another attachment row references" do
      post = create_post!()
      other = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "shared", filename: "shared.bin")

      Ash.create!(PgAttachment, %{name: "cover_image", post_id: other.id, blob_id: blob.id})

      assert {:ok, [_]} = AshStorage.Operations.purge(post, :cover_image)
      assert {:ok, _} = Ash.get(PgBlob, blob.id)
      assert AshStorage.Service.Test.exists?(blob.key)

      assert {:ok, [_]} = AshStorage.Operations.purge(other, :cover_image)
      assert {:error, _} = Ash.get(PgBlob, blob.id)
      refute AshStorage.Service.Test.exists?(blob.key)
    end

    test "a later hook that fails keeps the rows and the file" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "kept", filename: "kept.bin")

      assert {:error, _} =
               post
               |> Ash.Changeset.for_update(:purge_cover_image, %{})
               |> Ash.Changeset.after_action(fn _, _ -> {:error, "a later hook failed"} end)
               |> Ash.update()

      assert {:ok, _} = Ash.get(PgBlob, blob.id)
      assert AshStorage.Service.Test.exists?(blob.key)
      assert Ash.load!(post, :cover_image).cover_image.blob_id == blob.id
    end

    test "inside the caller's transaction, deletes the file before it commits" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "gone", filename: "gone.bin")

      log =
        capture_log(fn ->
          TestRepo.transaction(fn ->
            {:ok, [_]} = AshStorage.Operations.purge(post, :cover_image)
            TestRepo.rollback(:undo)
          end)
        end)

      refute log =~ "after_transaction"
      # The rows come back with the rollback; the file does not (#66)
      assert {:ok, _} = Ash.get(PgBlob, blob.id)
      refute AshStorage.Service.Test.exists?(blob.key)
    end
  end
end
