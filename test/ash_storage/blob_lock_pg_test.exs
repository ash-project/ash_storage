defmodule AshStorage.BlobLockPgTest do
  # Whoever removes a blob's last attachment, and whoever links a blob, holds
  # the lock on the blob's row. The races need real commits, so each action
  # runs on a connection of its own, outside the sandbox, and the rows are
  # deleted afterwards.
  use AshStorage.RepoCase, async: false

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.{PgAttachment, PgBlob, PgPost}
  alias Ecto.Adapters.SQL.Sandbox

  defp unboxed(fun), do: Sandbox.unboxed_run(TestRepo, fun)

  # Runs the action `build` returns on a connection of its own. Its
  # transaction stays open, after every hook of the library ran, until the
  # test sends `:go` to the returned pid.
  defp held(build, run) do
    test = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          build.()
          |> Ash.Changeset.after_action(fn _changeset, record ->
            send(test, {:holding, self()})

            receive do
              :go -> {:ok, record}
            end
          end)
          |> run.()
        end)
      end)

    assert_receive {:holding, pid}, 5_000
    Process.put(:held, [{task, pid} | Process.get(:held, [])])
    {task, pid}
  end

  # A test that fails while an action is held releases it, and waits for
  # every task, before its rows are deleted
  defp release_all do
    held = Process.get(:held, [])
    for {_task, pid} <- held, do: send(pid, :go)

    for task <- Enum.map(held, &elem(&1, 0)) ++ Process.get(:tasks, []),
        Process.alive?(task.pid) do
      Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)
    end
  end

  defp racing(fun) do
    task = Task.async(fn -> unboxed(fun) end)
    Process.put(:tasks, [task | Process.get(:tasks, [])])
    task
  end

  # Two posts, each with an attachment row for one blob
  defp shared_blob! do
    unboxed(fn ->
      [first, second] = for title <- ["first", "second"], do: Ash.create!(PgPost, %{title: title})
      {:ok, %{blob: blob}} = Operations.attach(first, :cover_image, "shared", filename: "s")

      Ash.Seed.seed!(PgAttachment, %{
        name: "cover_image",
        post_id: second.id,
        blob_id: blob.id,
        single: true
      })

      {first, second, blob}
    end)
  end

  defp blob_rows(blob) do
    unboxed(fn ->
      {Ash.get(PgBlob, blob.id),
       PgAttachment
       |> Ash.Query.filter(blob_id == ^blob.id)
       |> Ash.read!(action: :read_attachments)}
    end)
  end

  test "the second of two removals of a shared blob's last attachments waits, then removes it" do
    {first, second, blob} = shared_blob!()

    try do
      {held, pid} =
        held(fn -> Ash.Changeset.for_update(first, :purge_cover_image, %{}) end, &Ash.update/1)

      second_purge =
        racing(fn -> Operations.purge(second, :cover_image) end)

      # the second removal waits on the lock the first one holds
      assert Task.yield(second_purge, 300) == nil

      send(pid, :go)
      assert {:ok, _} = Task.await(held)
      assert {:ok, [_]} = Task.await(second_purge)

      # the blob is not kept, and no row references it
      assert {state, []} = blob_rows(blob)
      refute match?({:ok, %{state: :stored}}, state)
    after
      release_all()
      cleanup([first, second], [blob])
    end
  end

  test "an attach by blob id that races the purge of the blob's last attachment fails" do
    {first, second, blob} = shared_blob!()

    try do
      unboxed(fn -> Ash.bulk_destroy!(attachment_of(second), :destroy_attachment, %{}) end)

      {held, pid} =
        held(fn -> Ash.Changeset.for_update(first, :purge_cover_image, %{}) end, &Ash.update/1)

      attach = racing(fn -> attach_blob(second, blob) end)
      assert Task.yield(attach, 300) == nil

      send(pid, :go)
      assert {:ok, _} = Task.await(held)
      assert {:error, error} = Task.await(attach)
      assert Exception.message(error) =~ "blob_not_found"

      # the blob is not kept, and no row references it
      assert {state, []} = blob_rows(blob)
      refute match?({:ok, %{state: :stored}}, state)
    after
      release_all()
      cleanup([first, second], [blob])
    end
  end

  # With the `:purge_blob` trigger a host destroy marks the blob instead of
  # destroying its row, so the linker finds the row, in `:purging`
  test "an attach by blob id that races a destroy marking the blob fails" do
    {first, second, blob} = shared_blob!()

    try do
      unboxed(fn -> Ash.bulk_destroy!(attachment_of(second), :destroy_attachment, %{}) end)

      {held, pid} = held(fn -> Ash.Changeset.for_destroy(first, :destroy) end, &Ash.destroy/1)

      attach = racing(fn -> attach_blob(second, blob) end)
      assert Task.yield(attach, 300) == nil

      send(pid, :go)
      assert :ok = Task.await(held)
      assert {:error, error} = Task.await(attach)
      assert Exception.message(error) =~ "blob_not_found"

      assert {{:ok, %{state: :purging}}, []} = blob_rows(blob)
    after
      release_all()
      cleanup([first, second], [blob])
    end
  end

  defp attachment_of(post) do
    Ash.Query.filter(PgAttachment, post_id == ^post.id)
  end

  defp attach_blob(post, blob) do
    post
    |> Ash.Changeset.for_update(:update_cover_image_blob, %{cover_image_blob_id: blob.id})
    |> Ash.update()
  end

  defp cleanup(posts, blobs) do
    unboxed(fn ->
      for post <- posts do
        id = Ecto.UUID.dump!(post.id)
        TestRepo.query!("DELETE FROM storage_attachments WHERE post_id = $1", [id])
        TestRepo.query!("DELETE FROM posts WHERE id = $1", [id])
      end

      for blob <- blobs do
        TestRepo.query!("DELETE FROM storage_blobs WHERE id = $1", [Ecto.UUID.dump!(blob.id)])

        TestRepo.query!("DELETE FROM oban_jobs WHERE args -> 'primary_key' ->> 'id' = $1", [
          blob.id
        ])
      end
    end)

    Store.reset!()
  end
end
