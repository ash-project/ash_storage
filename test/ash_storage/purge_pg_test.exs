defmodule AshStorage.PurgePgTest do
  use AshStorage.RepoCase, async: false

  import ExUnit.CaptureLog

  require Ash.Query

  alias AshStorage.Test.{PgBlob, PgPost}

  defp create_post!(title \\ "test post") do
    PgPost
    |> Ash.Changeset.for_create(:create, %{title: title})
    |> Ash.create!()
  end

  defmodule DiskStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      services: [
        disk:
          {AshStorage.Service.Disk,
           root: Path.join(System.tmp_dir!(), "ash_storage_service_opts_test"), base_url: "/files"}
      ],
      host: AshStorage.PurgePgTest.DiskPost
  end

  defmodule DiskPost do
    @moduledoc false
    use AshStorage.Test.PgHost,
      storage: AshStorage.PurgePgTest.DiskStorage,
      attachments: [:cover_image],
      service: :disk,
      defaults: [:read, create: [:title]]
  end

  # A blob resource without a trigger, so that a purge runs in the call
  defmodule Untriggered do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.PurgePgTest.UntriggeredPost
  end

  defmodule UntriggeredPost do
    @moduledoc false
    use AshStorage.Test.PgHost, storage: AshStorage.PurgePgTest.Untriggered

    storage do
      has_many_attached(:documents, dependent: :purge)
    end
  end

  @disk_root Path.join(System.tmp_dir!(), "ash_storage_service_opts_test")

  describe "the service a row names" do
    setup do
      on_exit(fn -> File.rm_rf!(@disk_root) end)
    end

    test "attach stores the name of the host's service on the blob" do
      post = Ash.create!(DiskPost, %{title: "disk"})

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "image data", filename: "photo.jpg")

      assert Ash.get!(PgBlob, blob.id).service_name == "disk"
    end

    test "a purge deletes the file through the service of that name" do
      post = Ash.create!(DiskPost, %{title: "disk"})

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "image data", filename: "photo.jpg")

      assert File.exists?(Path.join(@disk_root, blob.key))
      assert {:ok, _} = AshStorage.Operations.purge(post, :cover_image)
      refute File.exists?(Path.join(@disk_root, blob.key))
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

      # The attachment still references the blob, so the purge refuses it
      assert {:error, _} = Ash.destroy(blob, action: :purge_blob)

      assert AshStorage.Service.Test.exists?(blob.key)
      assert {:ok, _} = Ash.get(PgBlob, blob.id)
    end

    test "keeps the blob when its file can't be deleted" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "image data", filename: "photo.jpg")

      AshStorage.Operations.detach(post, :cover_image)

      blob = Ash.Seed.update!(blob, %{service_name: "failing_delete"})

      log =
        capture_log(fn ->
          assert {:error,
                  %Ash.Error.Invalid{errors: [%AshStorage.Error.PurgeRefused{} = refused]}} =
                   Ash.destroy(blob, action: :purge_blob)

          assert refused.blob_id == blob.id
          assert refused.reason == :file_not_deleted
          refute inspect(refused) =~ blob.key
        end)

      # the service's error is in the log, with the key
      assert log =~ "the storage service is unavailable: status 503"
      assert log =~ blob.key

      assert AshStorage.Service.Test.exists?(blob.key)
      assert {:ok, _} = Ash.get(PgBlob, blob.id)
    end
  end

  # The `:failing_delete` service returns an error from `delete/2`
  describe "a service that refuses the delete" do
    alias AshStorage.Operations
    alias AshStorage.Service.Test, as: Store

    setup do
      post = Ash.create!(UntriggeredPost, %{title: "refused"})
      {:ok, %{blob: refused}} = Operations.attach(post, :documents, "1", filename: "1.txt")
      {:ok, %{blob: other}} = Operations.attach(post, :documents, "2", filename: "2.txt")
      Ash.Seed.update!(refused, %{service_name: "failing_delete"})
      %{post: post, refused: refused, other: other}
    end

    defp assert_only_refused_left(refused, other, log) do
      assert log =~ "could not purge the blob #{inspect(refused.id)}"
      refute log =~ "could not purge the blob #{inspect(other.id)}"

      assert Ash.get!(Untriggered.Blob, refused.id).state == :purging
      assert Store.exists?(refused.key)
      assert {:error, _} = Ash.get(Untriggered.Blob, other.id)
      refute Store.exists?(other.key)
    end

    test "purge/3 returns, removes the other blobs, and leaves the refused one marked",
         %{post: post, refused: refused, other: other} do
      log =
        capture_log(fn ->
          assert {:ok, [_, _]} = Operations.purge(post, :documents, all: true)
        end)

      assert Ash.load!(post, :documents).documents == []
      assert_only_refused_left(refused, other, log)
    end

    test "the destroy of a host with `dependent: :purge` succeeds, and does the same",
         %{post: post, refused: refused, other: other} do
      log = capture_log(fn -> assert :ok = Ash.destroy(post) end)

      assert {:error, _} = Ash.get(UntriggeredPost, post.id)
      assert_only_refused_left(refused, other, log)
    end

    test "purge_marked/2 leaves a blob marked whose variant's file is refused, with every row" do
      post = create_post!()

      {:ok, %{blob: source}} =
        Operations.attach(post, :cover_image, "x", filename: "x.txt", content_type: "text/plain")

      [variant | _] = Ash.load!(source, :variants).variants
      {:ok, [_]} = Operations.detach(post, :cover_image)
      Ash.Seed.update!(source, %{state: :purging})
      variant = Ash.Seed.update!(variant, %{service_name: "failing_delete"})

      log =
        capture_log(fn ->
          assert {:ok, %{purged: 0, restored: 0, errors: [{id, _reason}]}} =
                   Operations.purge_marked(PgBlob)

          assert id == source.id
        end)

      assert log =~ "could not purge the blob #{inspect(source.id)}"
      assert log =~ variant.key

      assert Ash.get!(PgBlob, source.id).state == :purging

      for blob <- [source, variant] do
        assert {:ok, _} = Ash.get(PgBlob, blob.id)
        assert Store.exists?(blob.key)
      end
    end
  end

  describe "the destroy of a host" do
    test "the destroyed record carries no private metadata" do
      post = create_post!()
      {:ok, _} = AshStorage.Operations.attach(post, :cover_image, "x", filename: "x.bin")

      assert {:ok, destroyed} = Ash.destroy(post, return_destroyed?: true)
      refute Map.has_key?(destroyed.__metadata__, :__ash_storage_marked__)
    end

    test "a `dependent: :detach` attachment's blob stays, with its file" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :documents, "doc data", filename: "doc.txt")

      Ash.destroy!(post)

      # File still exists (detach, not purge)
      assert AshStorage.Service.Test.exists?(blob.key)
      # Blob still exists and is NOT marked for purge
      existing_blob = Ash.get!(PgBlob, blob.id)
      assert existing_blob.state == :stored
    end
  end

  describe "purge action" do
    test "inside the caller's transaction that rolls back, keeps the rows and the file" do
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
      # Nothing is deleted before the transaction ends, so the rollback
      # brings back rows that still have their file
      assert Ash.get!(PgBlob, blob.id).state == :stored
      assert AshStorage.Service.Test.exists?(blob.key)
    end
  end

  # `PgPost` attaches through `PgAttachment`, `PgPolymorphicPost` through
  # `PgPolymorphicAttachment`, both over `PgBlob`. Before, the blob's delete
  # was refused by the other row's foreign key and the action failed.
  describe "a blob attached through two attachment resources" do
    setup do
      post = create_post!()
      other = Ash.create!(AshStorage.Test.PgPolymorphicPost, %{title: "other"})

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "shared", filename: "s")

      Ash.Seed.seed!(AshStorage.Test.PgPolymorphicAttachment, %{
        name: "cover_image",
        record_type: AshStorage.Info.record_type(AshStorage.Test.PgPolymorphicPost),
        record_id: other.id,
        blob_id: blob.id,
        single: true
      })

      %{post: post, other: other, blob: blob}
    end

    test "is kept by a purge at one host and removed with its last attachment",
         %{post: post, other: other, blob: blob} do
      assert {:ok, [_]} = AshStorage.Operations.purge(post, :cover_image)
      assert Ash.get!(PgBlob, blob.id).state == :stored
      assert AshStorage.Service.Test.exists?(blob.key)

      # gone, or marked for the `:purge_blob` job to remove
      assert {:ok, [_]} = AshStorage.Operations.purge(other, :cover_image)
      refute match?({:ok, %{state: :stored}}, Ash.get(PgBlob, blob.id))
    end

    test "is kept by a replacement", %{post: post, blob: blob} do
      assert {:ok, _} = AshStorage.Operations.attach(post, :cover_image, "new", filename: "n")
      assert Ash.get!(PgBlob, blob.id).state == :stored
      assert AshStorage.Service.Test.exists?(blob.key)
    end

    test "is kept by a host destroy", %{post: post, blob: blob} do
      assert :ok = Ash.destroy(post)
      assert Ash.get!(PgBlob, blob.id).state == :stored
      assert AshStorage.Service.Test.exists?(blob.key)
    end
  end
end
