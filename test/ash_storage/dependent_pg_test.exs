defmodule AshStorage.DependentPgTest do
  # The synchronous `dependent: :purge` destroy on Postgres: a blob resource
  # without AshOban, over the same tables as the Pg* test resources.
  use AshStorage.RepoCase, async: false

  alias AshStorage.Operations

  defmodule Sync do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.DependentPgTest.SyncPost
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
      blob_resource(AshStorage.DependentPgTest.Sync.Blob)
      attachment_resource(AshStorage.DependentPgTest.Sync.Attachment)

      has_one_attached(:cover_image)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]
    end
  end

  test "a destroy in the caller's transaction that fails later keeps the rows and the file" do
    post = Ash.create!(SyncPost, %{title: "kept"})
    {:ok, %{blob: blob}} = Operations.attach(post, :cover_image, "kept", filename: "kept.bin")

    TestRepo.transaction(fn ->
      post
      |> Ash.Changeset.for_destroy(:destroy)
      |> Ash.Changeset.after_action(fn _, _ -> {:error, "a later hook failed"} end)
      |> Ash.destroy()
    end)

    assert {:ok, _} = Ash.get(SyncPost, post.id)
    assert Ash.load!(post, :cover_image).cover_image.blob_id == blob.id
    assert {:ok, _} = Ash.get(Sync.Blob, blob.id)
    assert AshStorage.Service.Test.exists?(blob.key)
  end

  test "the destroyed record carries no private metadata" do
    post = Ash.create!(SyncPost, %{title: "meta"})
    {:ok, _} = Operations.attach(post, :cover_image, "gone", filename: "gone.bin")

    assert {:ok, destroyed} = Ash.destroy(post, return_destroyed?: true)
    refute Map.has_key?(destroyed.__metadata__, :__ash_storage_deletions__)
  end
end
