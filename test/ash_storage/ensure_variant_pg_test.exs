defmodule AshStorage.EnsureVariantPgTest do
  # `AshStorage.Operations.ensure_variant/4` and a variant another call
  # holds: what the wait finds when the row changes, and no wait. The
  # rows need real commits, so each call runs on a separate connection,
  # outside the sandbox, and the rows are deleted afterwards.
  use AshStorage.RepoCase, async: false

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.{PgBlob, PgPost}
  alias Ecto.Adapters.SQL.Sandbox

  defp unboxed(fun), do: Sandbox.unboxed_run(TestRepo, fun)

  setup do
    {post, source} =
      unboxed(fn ->
        post = Ash.create!(PgPost, %{title: "ensure"})

        {:ok, %{blob: source}} =
          Operations.attach(post, :cover_image, "hello",
            filename: "e.txt",
            content_type: "text/plain"
          )

        {post, source}
      end)

    on_exit(fn ->
      :erlang.trace_pattern({Process, :sleep, 1}, false, [:local])

      unboxed(fn ->
        TestRepo.query!("DELETE FROM storage_attachments WHERE post_id = $1", [
          Ecto.UUID.dump!(post.id)
        ])

        TestRepo.query!("DELETE FROM posts WHERE id = $1", [Ecto.UUID.dump!(post.id)])
        AshStorage.Test.Helpers.delete_variant_rows!(TestRepo, source.id)

        TestRepo.query!("DELETE FROM storage_blobs WHERE id = $1", [
          Ecto.UUID.dump!(source.id)
        ])

        AshStorage.Test.Helpers.delete_jobs_of_missing_blobs!(TestRepo)
      end)

      Store.reset!()
    end)

    # the eager variant the attach made, turned into the claim of another
    # call that is generating it now
    held =
      unboxed(fn ->
        source
        |> row(:eager_upper)
        |> Ash.Seed.update!(%{
          variant_status: :processing,
          state: :pending,
          ash_storage: %{"v" => 1, "variant" => %{"claim" => "another call"}},
          updated_at: DateTime.utc_now()
        })
      end)

    %{post: post, source: source, held: held}
  end

  defp row(source, name) do
    PgBlob
    |> Ash.Query.filter(variant_of_blob_id == ^source.id and variant_name == ^to_string(name))
    |> Ash.read_one!(action: :read_blobs, authorize?: false)
  end

  # `ensure_variant/4` in a task, on a separate connection. The task's calls
  # to `Process.sleep/1` are traced, so that the test knows when it waits.
  defp ensuring(post, wait_seconds) do
    task =
      Task.async(fn ->
        receive do
          :go -> :ok
        end

        unboxed(fn ->
          Operations.ensure_variant(post, :cover_image, :eager_upper, wait_seconds: wait_seconds)
        end)
      end)

    :erlang.trace_pattern({Process, :sleep, 1}, true, [:local])
    :erlang.trace(task.pid, true, [:call])
    send(task.pid, :go)
    task
  end

  # The task's result, and the time of each sleep it took
  defp awaiting(task) do
    result = Task.await(task, :infinity)
    ref = :erlang.trace_delivered(task.pid)

    receive do
      {:trace_delivered, _, ^ref} -> :ok
    end

    {result, sleeps(task.pid, [])}
  end

  defp sleeps(pid, acc) do
    receive do
      {:trace, ^pid, :call, {Process, :sleep, [ms]}} -> sleeps(pid, [ms | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Changes the held row once the task waits: it has read the row, found it
  # held, and will read it again after the sleep
  defp once_waiting(task, fun) do
    pid = task.pid
    assert_receive {:trace, ^pid, :call, {Process, :sleep, [250]}}, 30_000
    unboxed(fun)
  end

  test "a row that becomes ready while waiting is returned", %{post: post, held: held} do
    task = ensuring(post, 3_600)

    once_waiting(task, fn ->
      Ash.Seed.update!(held, %{
        variant_status: :ready,
        state: :stored,
        ash_storage: %{"v" => 1}
      })
    end)

    {result, _sleeps} = awaiting(task)

    assert {:ok, %{variant_status: :ready} = variant} = result
    assert variant.id == held.id
    assert variant.key == held.key
  end

  test "a row that fails while waiting is taken over and generated", %{
    post: post,
    held: held
  } do
    task = ensuring(post, 3_600)

    once_waiting(task, fn ->
      Ash.Seed.update!(held, %{
        variant_status: :failed,
        ash_storage: %{"v" => 1, "variant" => %{"error" => "the other call failed"}}
      })
    end)

    {result, _sleeps} = awaiting(task)

    assert {:ok, %{variant_status: :ready} = variant} = result
    assert variant.id == held.id
    refute variant.key == held.key
    assert Store.download(variant.key, []) == {:ok, "HELLO"}
  end

  test "a row that goes while waiting is generated again", %{
    post: post,
    source: source,
    held: held
  } do
    task = ensuring(post, 3_600)

    once_waiting(task, fn ->
      TestRepo.query!("DELETE FROM storage_blobs WHERE id = $1", [Ecto.UUID.dump!(held.id)])
    end)

    {result, _sleeps} = awaiting(task)

    assert {:ok, %{variant_status: :ready} = variant} = result
    refute variant.id == held.id
    assert variant.variant_of_blob_id == source.id
    assert Store.download(variant.key, []) == {:ok, "HELLO"}
  end

  test "`wait_seconds: 0` does not wait, and leaves the other call's claim", %{
    post: post,
    source: source,
    held: held
  } do
    assert {{:error, %AshStorage.Error.VariantUnavailable{} = error}, []} =
             awaiting(ensuring(post, 0))

    assert error.reason == :in_progress
    assert error.variant == :eager_upper
    assert error.blob_id == source.id

    row = unboxed(fn -> row(source, :eager_upper) end)
    assert row.variant_status == :processing
    assert row.ash_storage["variant"] == held.ash_storage["variant"]
  end
end
