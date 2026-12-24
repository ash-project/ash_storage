defmodule AshStorage.BlobStateExtPgTest do
  # Two updates of one extension's state at once, on connections of their
  # own outside the sandbox, so that the lock on the blob's row is real. The
  # row is deleted afterwards.
  use AshStorage.RepoCase, async: false

  alias AshStorage.BlobState
  alias AshStorage.Test.{Locks, PgBlob}
  alias Ecto.Adapters.SQL.Sandbox

  defp unboxed(fun), do: Sandbox.unboxed_run(TestRepo, fun)

  setup do
    blob =
      unboxed(fn ->
        Ash.Seed.seed!(PgBlob, %{
          key: "blob-state/" <> AshStorage.generate_key(),
          filename: "s.txt",
          service_name: "test"
        })
      end)

    on_exit(fn ->
      unboxed(fn ->
        TestRepo.query!("DELETE FROM storage_blobs WHERE id = $1", [Ecto.UUID.dump!(blob.id)])
      end)
    end)

    %{blob: blob}
  end

  test "the second of two updates from one copy waits for the first and sees its write",
       %{blob: blob} do
    test = self()
    increment = &Map.update(&1, "n", 1, fn n -> n + 1 end)

    first =
      Task.async(fn ->
        unboxed(fn ->
          BlobState.update_ext(blob, "counter", fn state ->
            send(test, {:holding, self(), Locks.backend_pid()})

            receive do
              :go -> increment.(state)
            end
          end)
        end)
      end)

    assert_receive {:holding, holder, backend}, 5_000

    second =
      Task.async(fn ->
        unboxed(fn ->
          BlobState.update_ext(blob, "counter", fn state ->
            send(test, {:second, state})
            increment.(state)
          end)
        end)
      end)

    # the second waits for the lock the first holds
    Locks.await_blocked_by(backend)
    refute_received {:second, _}

    send(holder, :go)
    assert {:ok, _} = Task.await(first, 5_000)
    assert {:ok, written} = Task.await(second, 5_000)

    assert_received {:second, %{"n" => 1}}
    assert {:ok, %{"n" => 2}} = BlobState.fetch_ext(written, "counter")
  end
end
