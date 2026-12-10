defmodule AshStorage.MarkThenPurgePgTest do
  # A blob that loses its last attachment is marked for purge; the file goes
  # in `:purge_blob`, after the action's transaction or in the trigger's job.
  # `Sync` has no trigger, so its purges run after the transaction.
  use AshStorage.RepoCase, async: false
  use Oban.Testing, repo: AshStorage.TestRepo

  import AshStorage.Test.Helpers, only: [worker: 2]
  import ExUnit.CaptureLog

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.{PgBlob, PgPost}
  alias AshStorage.TestRepo

  defmodule Sync do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.MarkThenPurgePgTest.SyncPost
  end

  defmodule SyncPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage]

    postgres do
      table "posts"
      repo(AshStorage.TestRepo)
    end

    storage do
      service({AshStorage.Service.Test, []})
      blob_resource(AshStorage.MarkThenPurgePgTest.Sync.Blob)
      attachment_resource(AshStorage.MarkThenPurgePgTest.Sync.Attachment)

      has_one_attached(:cover_image, dependent: :purge)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]
    end
  end

  defp attached!(host \\ SyncPost) do
    post = Ash.create!(host, %{title: "marked"})
    {:ok, %{blob: blob}} = Operations.attach(post, :cover_image, "file", filename: "f.txt")
    {post, blob}
  end

  # What removes the cover's attachment row: its purge, a replacement, or a
  # destroy of the host
  defp remove(:purge, post), do: {:ok, [_]} = Operations.purge(post, :cover_image)

  defp remove(:replace, post),
    do: {:ok, _} = Operations.attach(post, :cover_image, "new", filename: "n.txt")

  defp remove(:destroy, post), do: :ok = Ash.destroy(post)

  defp attachment_rows(blob) do
    Sync.Attachment
    |> Ash.Query.filter(blob_id == ^blob.id)
    |> Ash.read!(action: :read_attachments)
  end

  defp reload(blob), do: Ash.get!(Sync.Blob, blob.id, action: :read_blobs)

  for path <- [:purge, :replace, :destroy] do
    test "#{path} inside the caller's transaction marks the blob, for purge_marked/2" do
      {post, blob} = attached!()

      assert {:ok, _} = TestRepo.transaction(fn -> remove(unquote(path), post) end)

      assert reload(blob).state == :purging
      assert Store.exists?(blob.key)

      assert {:ok, %{purged: 1, errors: []}} = Operations.purge_marked(Sync.Blob)
      assert {:error, _} = Ash.get(Sync.Blob, blob.id)
      refute Store.exists?(blob.key)
    end

    # #95
    test "#{path} keeps the blob marked when its file can't be deleted" do
      {post, blob} = attached!()
      blob = Ash.Seed.update!(blob, %{service_name: AshStorage.Test.FailingDeleteService})

      log = capture_log(fn -> remove(unquote(path), post) end)

      assert [_] =
               log
               |> String.split("\n")
               |> Enum.filter(&(&1 =~ "could not purge the blob #{inspect(blob.id)}"))

      assert attachment_rows(blob) == []
      assert reload(blob).state == :purging
      assert Store.exists?(blob.key)

      Ash.Seed.update!(reload(blob), %{service_name: Store})
      assert {:ok, %{purged: 1, errors: []}} = Operations.purge_marked(Sync.Blob)
      assert {:error, _} = Ash.get(Sync.Blob, blob.id)
      refute Store.exists?(blob.key)
    end
  end

  # The hooks are registered outside the transaction, so they run inside it,
  # and Ash warns about that
  test "a purge built outside a transaction that rolls back keeps the file" do
    {post, blob} = attached!()
    changeset = Ash.Changeset.for_update(post, :purge_cover_image, %{})

    capture_log(fn ->
      TestRepo.transaction(fn ->
        {:ok, _} = Ash.update(changeset)
        TestRepo.rollback(:undo)
      end)
    end)

    assert reload(blob).state == :stored
    assert Store.exists?(blob.key)
  end

  test "with the trigger, a purge inside a transaction that rolls back leaves no job" do
    {post, blob} = attached!(PgPost)

    TestRepo.transaction(fn ->
      {:ok, [_]} = Operations.purge(post, :cover_image)
      TestRepo.rollback(:undo)
    end)

    refute_enqueued(worker: worker(PgBlob, :purge_blob))
    assert Ash.get!(PgBlob, blob.id).state == :stored
    assert Store.exists?(blob.key)
  end
end
