defmodule AshStorage.BlobResource.Changes.PurgeFile do
  @moduledoc """
  A change that deletes the file from storage when a blob is destroyed.

  This is used by the `:purge_blob` action on blob resources. It takes the
  lock on the blob's row and refuses a blob that an attachment row of any of
  the blob resource's attachment resources still references. Otherwise it
  destroys the blob's variants, whose rows reference it, and once the rows
  are gone it deletes the variants' files and then the blob's file, each with
  the service options stored on its row. A purge that a host's action runs
  hands over the host's attachment target in the private context, and its
  live service options are used under the stored ones.

  The files are deleted inside the action's transaction, so if a row can't be
  destroyed every file is kept, and if a file can't be deleted the destroy is
  rolled back. Where the data layer has no transactions nothing can be rolled
  back, so each file is deleted before its row instead, and a file that can't
  be deleted fails the purge with its row still there. Services treat
  deleting a missing file as success, so a purge that fails after some files
  are gone can be retried.

  A blob in `:purging` that is refused because a row references it goes back
  to `:stored` once the action's transaction has ended, with a warning in the
  log. Inside a transaction someone else opened it stays `:purging`, and the
  next purge outside one puts it back.
  """
  use Ash.Resource.Change

  alias AshStorage.Pipeline.{Hooks, Lock, Purge, Scope}

  @impl true
  def change(changeset, _opts, context) do
    nested? = Hooks.nested?(changeset)

    changeset
    |> Ash.Changeset.before_action(fn changeset ->
      scope = Scope.from_change(changeset, context)
      target = changeset.context[:private][:ash_storage_target]

      with {:ok, blob} <- Lock.blob(changeset.data, scope),
           {:ok, false} <- Purge.referenced?(blob, scope),
           {:ok, variant_deletions} <- Purge.destroy_variants(blob, scope, target),
           {:ok, deletions} <- Purge.delete_or_defer(blob, scope, target) do
        Ash.Changeset.put_context(
          changeset,
          :__ash_storage_purge__,
          variant_deletions ++ deletions
        )
      else
        {:ok, true} -> Ash.Changeset.add_error(changeset, in_use(changeset.data))
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    end)
    |> Ash.Changeset.after_action(fn changeset, record ->
      changeset.context.__ash_storage_purge__
      |> Enum.reduce_while({:ok, record}, fn deletion, result ->
        case Purge.delete_file(deletion) do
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

  defp in_use(blob) do
    "AshStorage does not purge the blob #{inspect(AshStorage.Pipeline.BlobKey.value(blob))} " <>
      "of #{inspect(blob.__struct__)}: an attachment row still references it"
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
