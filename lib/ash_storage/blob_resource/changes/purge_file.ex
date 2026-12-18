defmodule AshStorage.BlobResource.Changes.PurgeFile do
  @moduledoc false
  # A change that deletes the file from storage when a blob is destroyed.
  #
  # This is used by the `:purge_blob` action on blob resources. It takes the
  # lock on the blob's row and refuses a blob that an attachment row of any of
  # the blob resource's attachment resources still references. Otherwise it
  # destroys the blob's variants, whose rows reference it, and once the rows
  # are gone it deletes the variants' files and then the blob's file, each
  # through the service its row names. A purge that a host's action runs hands
  # over the host's attachment target in the private context, which the
  # service's context then carries.
  #
  # The files are deleted inside the action's transaction, so if a row can't be
  # destroyed every file is kept, and if a file can't be deleted the destroy is
  # rolled back. Where the data layer has no transactions nothing can be rolled
  # back, so each file is deleted before its row instead, and a file that can't
  # be deleted fails the purge with its row still there. Services treat
  # deleting a missing file as success, so a purge that fails after some files
  # are gone can be retried.
  #
  # A blob that is no longer `:purging` once its row is locked is refused
  # with `Ash.Error.Changes.StaleRecord`, and its row and file are left as
  # they are, when the action runs as the job of the blob resource's AshOban
  # trigger named `:purge_blob`, or when it was given the blob as `:purging`:
  # the blob was put back meanwhile, as an attach puts back a variant that
  # `AshStorage.Operations.prune_variants/2` marked. The job reads the row
  # again before the action runs, so the blob it hands over is never older
  # than the row. Called any other way, a blob given as `:stored` is purged.
  #
  # A blob that a row references is refused with
  # `AshStorage.Error.PurgeRefused`, reason `:in_use`, and a file that cannot
  # be deleted with reason `:file_not_deleted`. A blob in `:purging` that is
  # refused because a row references it goes back
  # to `:stored` once the action's transaction has ended, with a warning in the
  # log. Inside a transaction someone else opened it stays `:purging`, and the
  # next purge outside one puts it back.
  use Ash.Resource.Change

  alias AshStorage.Pipeline.{Hooks, Lock, Purge, Scope, Triggers}

  @impl true
  def change(changeset, _opts, context) do
    nested? = Hooks.nested?(changeset)

    changeset
    |> Ash.Changeset.before_action(fn changeset ->
      scope = Scope.from_change(changeset, context)
      target = changeset.context[:private][:ash_storage_target]

      with {:ok, blob} <- Lock.blob(changeset.data, scope),
           :ok <- still_marked(changeset, blob),
           {:ok, false} <- Purge.referenced?(blob, scope),
           {:ok, variant_deletions} <- Purge.destroy_variants(blob, scope, target),
           {:ok, deletions} <- Purge.delete_or_defer(blob, scope, target) do
        Ash.Changeset.put_context(
          changeset,
          :__ash_storage_purge__,
          variant_deletions ++ deletions
        )
      else
        {:ok, true} ->
          Ash.Changeset.add_error(changeset, in_use(changeset.data))

        :unmarked ->
          Ash.Changeset.add_error(changeset, unmarked(changeset.data))

        {:error, :blob_not_found} ->
          Ash.Changeset.add_error(
            changeset,
            Ash.Error.Query.NotFound.exception(resource: changeset.resource)
          )

        {:error, error} ->
          Ash.Changeset.add_error(changeset, error)
      end
    end)
    |> Ash.Changeset.after_action(fn changeset, record ->
      changeset.context.__ash_storage_purge__
      |> Enum.reduce_while({:ok, record}, fn deletion, result ->
        case Purge.delete_purged(deletion, changeset.data) do
          :ok -> {:cont, result}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end)
    |> restore_after_transaction(nested?, context)
  end

  @impl true
  def atomic(_changeset, _opts, _context) do
    {:not_atomic, "deleting the file from storage requires the record being destroyed"}
  end

  # A blob that is no longer marked under the lock was put back meanwhile,
  # as an attach puts back a variant that a prune marked. Its purge was
  # decided on the mark, which is gone. The job hands over the row it read
  # again just before, so there it is the locked state that counts.
  defp still_marked(_changeset, %{state: :purging}), do: :ok

  defp still_marked(changeset, _locked) do
    cond do
      changeset.data.state == :purging -> :unmarked
      Triggers.job?(changeset.context, changeset.resource, :purge_blob) -> :unmarked
      true -> :ok
    end
  end

  # The row is not what the purge was decided on: a job cancels on this
  defp unmarked(%resource{} = blob) do
    key = AshStorage.Pipeline.BlobKey.name(resource)

    Ash.Error.Changes.StaleRecord.exception(
      resource: resource,
      filter: %{key => AshStorage.Pipeline.BlobKey.value(blob), :state => :purging}
    )
  end

  defp in_use(blob) do
    %AshStorage.Error.PurgeRefused{
      blob_id: AshStorage.Pipeline.BlobKey.value(blob),
      reason: :in_use
    }
  end

  # On failure the hook gets the changeset from before the transaction, so the
  # refusal cannot tell it what happened; `Purge.restore/2` looks for itself.
  defp restore_after_transaction(changeset, true, _context), do: changeset

  defp restore_after_transaction(changeset, false, context) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:error, _} = result ->
        Purge.restore(changeset.data, Scope.from_change(changeset, context))
        result

      _changeset, result ->
        result
    end)
  end
end
