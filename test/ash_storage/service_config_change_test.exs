defmodule AshStorage.ServiceConfigChangeTest do
  # Mutates application config; keep it out of the async pool.
  use ExUnit.Case, async: false

  import AshStorage.Test.Helpers, only: [source: 1]

  alias AshStorage.Operations
  alias AshStorage.Service.Context
  alias AshStorage.Test.{Blob, ConfigurablePost}

  @root Path.join(System.tmp_dir!(), "ash_storage_service_config_change")
  @old_root Path.join(@root, "old")
  @new_root Path.join(@root, "new")

  setup do
    File.rm_rf!(@root)

    on_exit(fn ->
      Application.delete_env(:ash_storage, AshStorage.Test.Blob)
      File.rm_rf!(@root)
    end)
  end

  defp use_root(root, services \\ []) do
    Application.put_env(:ash_storage, AshStorage.Test.Blob,
      services: [configurable: disk(root)] ++ services
    )
  end

  defp disk(root), do: {AshStorage.Service.Disk, root: root, base_url: "/files"}

  # A post whose avatar was uploaded while files went to the old root, after
  # which the configured service moved to the new root.
  defp post_with_avatar_in_old_root do
    use_root(@old_root)

    post =
      ConfigurablePost
      |> Ash.Changeset.for_create(:create, %{title: "spring sale"})
      |> Ash.create!()

    {:ok, %{blob: blob, record: post}} =
      Operations.attach(post, :avatar, "old avatar", filename: "old.jpg")

    assert File.exists?(Path.join(@old_root, blob.key))

    use_root(@new_root)
    {post, blob}
  end

  # A post whose avatar went to the old root under the name `:archive`, which
  # the host named then; it names `:configurable`, on the new root, now. The
  # row names the service its file is in.
  defp post_with_avatar_in_archive do
    {post, blob} = post_with_avatar_in_old_root()
    use_root(@new_root, archive: disk(@old_root))
    blob = Ash.Seed.update!(blob, %{service_name: "archive"})
    {post, blob}
  end

  test "a name redefined in config is used by the next upload" do
    {post, blob} = post_with_avatar_in_old_root()

    {:ok, %{blob: new_blob}} = Operations.attach(post, :avatar, "new avatar", filename: "new.jpg")

    assert File.read!(Path.join(@new_root, new_blob.key)) == "new avatar"
    refute File.exists?(Path.join(@old_root, new_blob.key))
    refute File.exists?(Path.join(@new_root, blob.key))
  end

  test "purge deletes the file from the blob's service" do
    {post, blob} = post_with_avatar_in_archive()

    assert {:ok, _} = Operations.purge(post, :avatar)

    refute File.exists?(Path.join(@old_root, blob.key))
    assert {:error, _} = Ash.get(Blob, blob.id)
  end

  test "replacing via attach deletes the old file from the blob's service" do
    {post, blob} = post_with_avatar_in_archive()

    {:ok, %{blob: new_blob}} = Operations.attach(post, :avatar, "new avatar", filename: "new.jpg")

    refute File.exists?(Path.join(@old_root, blob.key))
    assert File.exists?(Path.join(@new_root, new_blob.key))
  end

  test "replacing via AttachBlob deletes the old file from the blob's service" do
    {post, blob} = post_with_avatar_in_archive()

    # Disk takes no direct uploads, so the host's name moves to the Test service
    Application.put_env(:ash_storage, AshStorage.Test.Blob,
      services: [configurable: {AshStorage.Service.Test, []}, archive: disk(@old_root)]
    )

    {:ok, upload} =
      Operations.prepare_direct_upload(ConfigurablePost, :avatar,
        filename: "new.jpg",
        byte_size: byte_size("new avatar")
      )

    new_blob = AshStorage.Test.Helpers.prepared_blob!(upload, Blob)
    {:ok, _} = AshStorage.Service.Test.upload(new_blob.key, source("new avatar"), Context.new([]))

    post
    |> Ash.Changeset.for_update(:attach_avatar_blob, %{
      avatar_blob_id: AshStorage.Test.Helpers.signed_id(new_blob, ConfigurablePost, :avatar)
    })
    |> Ash.update!()

    refute File.exists?(Path.join(@old_root, blob.key))
    assert AshStorage.Service.Test.exists?(new_blob.key)
  end

  test "replacing via a file argument deletes the old file from the blob's service" do
    {post, blob} = post_with_avatar_in_archive()

    path = Path.join(@root, "new.jpg")
    File.write!(path, "new avatar")

    post
    |> Ash.Changeset.for_update(:update_avatar_file, %{avatar_file: Ash.Type.File.from_path(path)})
    |> Ash.update!()

    refute File.exists?(Path.join(@old_root, blob.key))
  end
end
