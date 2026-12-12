defmodule AshStorage.BlobKeyNamePgTest do
  # A blob resource on Postgres whose key is a UUID named `:uid` (#84), with
  # AshOban triggers. Its tables are created by the setup inside the test's
  # transaction, so the test migrations stay as they are.
  use AshStorage.RepoCase, async: false
  use Oban.Testing, repo: AshStorage.TestRepo

  import AshStorage.Test.Helpers, only: [direct_upload!: 3, drain: 2, signed_id: 3, worker: 2]

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.TestRepo

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      blob_key: {:uid, :uuid},
      tables: {"storage_uid_blobs", "storage_uid_attachments"},
      host: AshStorage.BlobKeyNamePgTest.Storage.Post,
      oban: [triggers: [:purge_blob, :run_pending_variants, :run_pending_analyzers]]

    defmodule Post do
      @moduledoc false
      use AshStorage.Test.PgPostResource,
        storage:
          {AshStorage.BlobKeyNamePgTest.Storage.Blob,
           AshStorage.BlobKeyNamePgTest.Storage.Attachment}
    end
  end

  alias __MODULE__.Storage.{Blob, Post}

  @analyzer "test_analyzer"

  setup do
    for sql <- [
          "CREATE TABLE storage_uid_blobs (LIKE storage_blobs INCLUDING ALL)",
          "ALTER TABLE storage_uid_blobs RENAME COLUMN id TO uid",
          """
          ALTER TABLE storage_uid_blobs ADD FOREIGN KEY (variant_of_blob_id)
            REFERENCES storage_uid_blobs (uid)
          """,
          "CREATE TABLE storage_uid_attachments (LIKE storage_attachments INCLUDING ALL)",
          """
          ALTER TABLE storage_uid_attachments ADD FOREIGN KEY (blob_id)
            REFERENCES storage_uid_blobs (uid)
          """,
          """
          ALTER TABLE storage_uid_attachments ADD FOREIGN KEY (post_id)
            REFERENCES posts (id) ON DELETE SET NULL
          """
        ] do
      TestRepo.query!(sql)
    end

    :ok
  end

  test "attach, replace and the variant job" do
    post = Ash.create!(Post, %{title: "uid"})

    {:ok, %{blob: old}} =
      Operations.attach(post, :cover_image, "old", filename: "o.txt", content_type: "text/plain")

    assert [eager] = Ash.load!(old, :variants).variants
    assert eager.variant_of_blob_id == old.uid
    assert_enqueued(worker: worker(Blob, :run_pending_variants))
    assert %{failure: 0} = drain(Blob, :run_pending_variants)

    variants = Ash.load!(old, :variants).variants
    assert Enum.sort(Enum.map(variants, & &1.variant_name)) == ["eager_upper", "oban_upper"]

    {:ok, %{blob: new}} =
      Operations.attach(post, :cover_image, "new", filename: "n.txt", content_type: "text/plain")

    assert Ash.load!(post, cover_image: :blob).cover_image.blob.uid == new.uid
    assert Ash.get!(Blob, old.uid).state == :purging
    assert %{failure: 0} = drain(Blob, :purge_blob)

    for blob <- [old | variants] do
      assert {:error, _} = Ash.get(Blob, blob.uid)
      refute Store.exists?(blob.key)
    end
  end

  test "the analyzer job" do
    post = Ash.create!(Post, %{title: "uid"})

    {:ok, %{blob: blob}} =
      Operations.attach(post, :report, "one\ntwo",
        filename: "r.txt",
        content_type: "text/plain"
      )

    assert Ash.get!(Blob, blob.uid).pending_analyzers
    assert %{failure: 0} = drain(Blob, :run_pending_analyzers)

    blob = Ash.get!(Blob, blob.uid)
    assert blob.ash_storage["analyzers"][@analyzer]["status"] == "complete"
    assert blob.analysis["test_analyzer"]["line_count"] == 2
  end

  test "detach and purge by blob_id" do
    post = Ash.create!(Post, %{title: "uid"})
    {:ok, %{blob: one}} = Operations.attach(post, :documents, "1", filename: "1.txt")
    {:ok, %{blob: two}} = Operations.attach(post, :documents, "2", filename: "2.txt")

    assert {:ok, [%{blob_id: id}]} = Operations.detach(post, :documents, blob_id: one.uid)
    assert id == one.uid
    assert {:ok, _} = Ash.get(Blob, one.uid)

    assert {:ok, [_]} = Operations.purge(post, :documents, blob_id: to_string(two.uid))
    assert Ash.get!(Blob, two.uid).state == :purging
    assert %{failure: 0} = drain(Blob, :purge_blob)
    assert {:error, _} = Ash.get(Blob, two.uid)
    refute Store.exists?(two.key)
    assert Ash.load!(post, :documents).documents == []
  end

  test "a host destroy leaves the blob and its variants to the purge job" do
    post = Ash.create!(Post, %{title: "uid"})

    {:ok, %{blob: blob}} =
      Operations.attach(post, :cover_image, "x", filename: "x.txt", content_type: "text/plain")

    [variant] = Ash.load!(blob, :variants).variants
    Ash.destroy!(post)

    assert Ash.get!(Blob, blob.uid).state == :purging
    assert_enqueued(worker: worker(Blob, :purge_blob))
    assert %{failure: 0} = drain(Blob, :purge_blob)

    for blob <- [blob, variant] do
      assert {:error, _} = Ash.get(Blob, blob.uid)
      refute Store.exists?(blob.key)
    end
  end

  test "a direct upload attached by its key" do
    post = Ash.create!(Post, %{title: "uid"})
    blob = direct_upload!(Post, :cover_image, "direct")

    post
    |> Ash.Changeset.for_update(:update_cover_image_blob, %{
      cover_image_blob_id: signed_id(blob, Post, :cover_image)
    })
    |> Ash.update!()

    assert Ash.load!(post, cover_image: :blob).cover_image.blob.uid == blob.uid
    assert Ash.get!(Blob, blob.uid).state == :stored
  end
end
