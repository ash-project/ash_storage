defmodule AshStorage.StateUpdatePgTest do
  # The library's writes to a blob's own state (`ash_storage`, with
  # `pending_analyzers`) read the row again under its lock, and go through
  # the blob resource's `:update_blob` action, whose notification Ash handles
  # as it handles any action's: sent after the transaction it runs in
  # commits, and not at all when that one rolls back.
  use AshStorage.RepoCase, async: false

  import ExUnit.CaptureLog

  alias AshStorage.Pipeline.{Scope, State}

  defmodule Notifier do
    @moduledoc false
    # Tells the test process which action notified, and whether a transaction
    # was still open then
    use Ash.Notifier

    @impl true
    def notify(%Ash.Notifier.Notification{action: action, resource: resource}) do
      send(self(), {:notified, action.name, Ash.DataLayer.in_transaction?(resource)})
      :ok
    end
  end

  defmodule Blob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage.BlobResource],
      simple_notifiers: [AshStorage.StateUpdatePgTest.Notifier]

    postgres do
      table "storage_blobs"
      repo(AshStorage.TestRepo)
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      # an action of the application's, whose hook writes the blob's state
      update :outer do
        require_atomic? false
      end
    end
  end

  setup do
    blob =
      Ash.Seed.seed!(Blob, %{
        key: "state/" <> AshStorage.generate_key(),
        filename: "s.txt",
        service_name: AshStorage.Service.Test
      })

    %{blob: blob}
  end

  defp mark(blob),
    do: State.update(blob, Scope.from_opts([]), fn _ -> {:ok, %{pending_analyzers: true}} end)

  test "the function gets the row as stored, not the copy it was given", %{blob: blob} do
    Ash.Seed.update!(blob, %{
      ash_storage: %{"v" => 1, "analyzers" => %{"a" => %{"status" => "pending"}}}
    })

    assert {:ok, written} =
             State.update(blob, Scope.from_opts([]), fn fresh ->
               {:ok, %{pending_analyzers: State.pending_analyzers?(fresh)}}
             end)

    assert written.pending_analyzers
    assert State.analyzers(written) == %{"a" => %{"status" => "pending"}}
  end

  test "outside a transaction, the notification is sent once the write has committed",
       %{blob: blob} do
    assert {:ok, %{pending_analyzers: true}} = mark(blob)

    assert_received {:notified, :update_blob, false}
    refute_received {:notified, _, _}
  end

  test "inside Ash.transact/3, it is sent after that transaction commits", %{blob: blob} do
    assert {:ok, _} =
             Ash.transact(Blob, fn ->
               {:ok, _} = mark(blob)
               refute_received {:notified, _, _}
               :ok
             end)

    assert_received {:notified, :update_blob, false}
  end

  test "an error from the function leaves the caller's transaction and its later writes alone",
       %{blob: blob} do
    assert {:ok, :done} =
             Ash.transact(Blob, fn ->
               assert {:error, :refused} =
                        State.update(blob, Scope.from_opts([]), fn _ -> {:error, :refused} end)

               {:ok, _} = mark(blob)
               :done
             end)

    assert Ash.get!(Blob, blob.id).pending_analyzers
    assert_received {:notified, :update_blob, false}
  end

  test "inside Ash.transact/3 that rolls back, it is not sent", %{blob: blob} do
    assert {:error, _} =
             Ash.transact(Blob, fn ->
               {:ok, _} = mark(blob)
               {:error, :rolled_back}
             end)

    refute_received {:notified, _, _}
    refute Ash.get!(Blob, blob.id).pending_analyzers
  end

  test "inside another action's after_action hook, it is sent after that action commits",
       %{blob: blob} do
    assert {:ok, _} =
             blob
             |> Ash.Changeset.for_update(:outer, %{})
             |> Ash.Changeset.after_action(fn _changeset, record ->
               {:ok, _} = mark(record)
               refute_received {:notified, _, _}
               {:ok, record}
             end)
             |> Ash.update()

    assert_received {:notified, :update_blob, false}
    assert_received {:notified, :outer, false}
  end

  test "inside another action that fails after the write, it is not sent", %{blob: blob} do
    assert {:error, _} =
             blob
             |> Ash.Changeset.for_update(:outer, %{})
             |> Ash.Changeset.after_action(fn _changeset, record ->
               {:ok, _} = mark(record)
               {:error, "failed after the write"}
             end)
             |> Ash.update()

    refute_received {:notified, _, _}
    refute Ash.get!(Blob, blob.id).pending_analyzers
  end

  test "inside a transaction opened on the data layer directly, Ash logs it as missed",
       %{blob: blob} do
    log =
      capture_log(fn ->
        assert {:ok, :ok} =
                 Ash.DataLayer.transaction(Blob, fn ->
                   {:ok, _} = mark(blob)
                   :ok
                 end)
      end)

    assert log =~ "Missed 1 notifications"
    refute_received {:notified, _, _}
  end
end
