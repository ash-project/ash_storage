defmodule AshStorage.BlobResource.Changes.Sweep do
  @moduledoc false
  # A change that marks an unattached blob for purge, for the `:sweep_blob`
  # action.
  #
  # It takes the lock on the blob's row and checks again what the sweep's
  # query found: a source blob, not marked for purge, older than the blob
  # resource's `grace_period` by its `updated_at`, and referenced by no
  # attachment row. Such a blob is marked `:purging`; any other is left as it
  # is, and the action succeeds.
  #
  # A marked blob is purged as a removed attachment's blob is: with an AshOban
  # trigger named `:purge_blob` its job is enqueued in the action's
  # transaction; without it `:purge_blob` runs once the transaction has ended,
  # and inside a transaction someone else opened the blob stays `:purging`.
  use Ash.Resource.Change

  # ash_oban is optional: a trigger exists only where it is present
  @compile {:no_warn_undefined, {AshOban, :run_trigger, 3}}

  alias AshStorage.BlobResource.Info
  alias AshStorage.Pipeline.{Hooks, Lock, Purge, Scope, Triggers}

  @swept :__ash_storage_swept__

  @impl true
  def change(changeset, _opts, context) do
    nested? = Hooks.nested?(changeset)

    changeset
    |> Ash.Changeset.before_action(fn changeset ->
      scope = Scope.from_change(changeset, context)

      with {:ok, blob} <- Lock.blob(changeset.data, scope),
           true <- candidate?(blob),
           {:ok, false} <- Purge.referenced?(blob, scope) do
        changeset
        |> Ash.Changeset.force_change_attribute(:state, :purging)
        |> Ash.Changeset.put_context(@swept, true)
      else
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
        _kept -> changeset
      end
    end)
    |> Ash.Changeset.after_action(fn changeset, record ->
      if changeset.context[@swept] && Triggers.declared?(record.__struct__, :purge_blob) do
        scope = Scope.from_change(changeset, context)
        AshOban.run_trigger(record, :purge_blob, Scope.job_opts(scope, record.__struct__))
      end

      {:ok, record}
    end)
    |> purge_after_transaction(nested?, context)
  end

  @impl true
  def atomic(_changeset, _opts, _context) do
    {:not_atomic, "the blob is checked under the lock on its row"}
  end

  defp candidate?(%{variant_of_blob_id: nil, state: state, updated_at: updated_at} = blob)
       when state != :purging do
    seconds = blob.__struct__ |> Info.grace_period() |> Info.seconds()
    DateTime.compare(updated_at, DateTime.add(DateTime.utc_now(), -seconds)) == :lt
  end

  defp candidate?(_blob), do: false

  # `AshStorage.Operations.sweep/2` purges what it marked itself, to count it
  defp purge_after_transaction(changeset, true, _context), do: changeset

  defp purge_after_transaction(changeset, false, context) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, record} = result ->
        purge? =
          changeset.context[@swept] && !changeset.context[:private][:ash_storage_sweep?] &&
            !Triggers.declared?(record.__struct__, :purge_blob) &&
            !Ash.DataLayer.in_transaction?(changeset.resource)

        if purge?, do: Purge.execute([record], Scope.from_change(changeset, context))
        result

      _changeset, result ->
        result
    end)
  end
end
