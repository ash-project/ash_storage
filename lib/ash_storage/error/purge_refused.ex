defmodule AshStorage.Error.PurgeRefused do
  @moduledoc """
  A blob that the `:purge_blob` action of its blob resource did not purge.

  A caller sees it as the error of the `:purge_blob` action, inside
  `Ash.Error.Invalid`: from the action's AshOban job, from the purge of a
  host's attachment, and in the `errors` of
  `AshStorage.Operations.purge_marked/2`, `sweep/2` and `prune_variants/2`.
  The blob's row and its file are left as they are.

  - `:blob_id` - the primary key of the blob
  - `:reason` - why:
    - `:in_use` - an attachment row still references the blob. A blob
      that was marked for purge goes back to `:stored` once the action's
      transaction has ended
    - `:file_not_deleted` - the service did not delete the blob's file, or
      a variant's file; the error of the service is logged with the key.
      A later purge tries again

  A blob that is not `:purging` under the lock is refused with
  `Ash.Error.Changes.StaleRecord` instead when the action runs as the job
  of the trigger named `:purge_blob`, on which AshOban cancels the job, or
  when the action was given the blob as `:purging`: it was put back since
  it was marked. A blob whose row is gone is refused with
  `Ash.Error.Query.NotFound`.
  """
  use Splode.Error, fields: [:blob_id, :reason], class: :invalid

  @type t :: %__MODULE__{
          blob_id: term(),
          reason: :in_use | :file_not_deleted | nil
        }

  @impl true
  def message(error) do
    "AshStorage did not purge the blob #{inspect(error.blob_id)}: " <>
      case error.reason do
        :in_use -> "an attachment row still references it"
        :file_not_deleted -> "its file could not be deleted"
        other -> inspect(other)
      end
  end
end
