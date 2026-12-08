defmodule AshStorage.Pipeline.Triggers do
  @moduledoc false
  # The AshOban triggers AshStorage enqueues its jobs on, found by name:
  # `:purge_blob`, `:run_pending_analyzers` and `:run_pending_variants`. Each
  # runs the action of its name, which the blob resource's compile checks.
  # Other triggers on these actions, under other names, are the
  # application's, and the library does not enqueue on them.

  @doc "Whether `blob_resource` has an AshOban trigger named `name`."
  @spec declared?(Ash.Resource.t(), atom()) :: boolean()
  def declared?(blob_resource, name) do
    Code.ensure_loaded?(AshOban.Info) and
      AshOban.Info.oban_trigger(blob_resource, name) != nil
  end
end
