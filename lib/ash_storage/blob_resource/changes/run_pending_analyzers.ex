defmodule AshStorage.BlobResource.Changes.RunPendingAnalyzers do
  @moduledoc false
  # A change that runs all pending analyzers for a blob.
  #
  # Used by the `:run_pending_analyzers` action, typically triggered by AshOban.
  # Runs each analyzer whose entry is `"pending"`, with the module and options
  # its declaration has now, found through the blob's attachment rows. An entry
  # that no declaration has any more becomes `"stale"`.
  use Ash.Resource.Change

  alias AshStorage.Pipeline.Scope

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.after_action(changeset, fn changeset, blob ->
      opts = changeset |> Scope.from_change(context) |> Scope.to_opts()
      AshStorage.Pipeline.Analysis.run_all_pending(blob, opts)
    end)
  end
end
