defmodule AshStorage.BlobResource.Changes.CompleteAnalysis do
  @moduledoc false
  # The change of the `:complete_analysis` action: records one analyzer's
  # outcome on the blob.
  #
  # It reads the blob's row again under the lock on it, inside the action's
  # transaction, sets the analyzer's entry to the `status` argument with the
  # `error` argument, if any, puts the `result` argument of a `"complete"`
  # outcome, with string keys, under the analyzer's name in `analysis`, and
  # clears `pending_analyzers` once no entry is pending. Two completions that start from
  # one stale copy of the blob therefore both land. On a data layer without row
  # locks (ETS, Mnesia) the read and the write are not guarded.
  #
  # An `analyzer` the blob has no entry for, or a status that is not one an
  # outcome has, is an `Ash.Error.Changes.InvalidArgument`, and nothing is
  # written.
  use Ash.Resource.Change

  alias AshStorage.Pipeline.{Lock, Scope, State}

  @statuses ["complete", "error", "skipped", "stale"]

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      name = Ash.Changeset.get_argument(changeset, :analyzer)
      status = Ash.Changeset.get_argument(changeset, :status)

      with :ok <- check_status(status),
           {:ok, fresh} <- Lock.blob(changeset.data, Scope.from_change(changeset, context)),
           {:ok, entry} <- fetch_entry(fresh, name) do
        state =
          State.put_analyzer(
            State.read(fresh),
            name,
            entry
            |> Map.put("status", status)
            |> put_or_delete("error", Ash.Changeset.get_argument(changeset, :error))
          )

        analysis =
          if status == "complete" do
            result = Ash.Changeset.get_argument(changeset, :result) || %{}
            Map.put(fresh.analysis || %{}, name, State.stringify_keys(result))
          else
            fresh.analysis || %{}
          end

        # The write compares with the row as read here, not with the copy the
        # caller had
        %{changeset | data: fresh}
        |> Ash.Changeset.force_change_attributes(%{
          ash_storage: state,
          analysis: analysis,
          pending_analyzers: fresh.pending_analyzers and State.pending_analyzers?(state)
        })
      else
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    end)
  end

  defp check_status(status) when status in @statuses, do: :ok

  defp check_status(status) do
    {:error,
     Ash.Error.Changes.InvalidArgument.exception(
       field: :status,
       message: "must be one of #{Enum.map_join(@statuses, ", ", &inspect/1)}, got: %{status}",
       vars: [status: status]
     )}
  end

  defp fetch_entry(blob, name) do
    case State.analyzer(blob, name) do
      nil ->
        {:error,
         Ash.Error.Changes.InvalidArgument.exception(
           field: :analyzer,
           message: "the blob has no analyzer named %{name}",
           vars: [name: name]
         )}

      entry ->
        {:ok, entry}
    end
  end

  # An outcome without an error clears the reason an earlier run left
  defp put_or_delete(entry, key, nil), do: Map.delete(entry, key)
  defp put_or_delete(entry, key, value), do: Map.put(entry, key, value)
end
