defmodule AshStorage.Pipeline.Purge do
  @moduledoc false
  # Removing blobs. A blob that lost its last attachment row is marked for
  # purge (`:purging`) in the action that removed the row. Only the blob
  # resource's `:purge_blob` action destroys a blob's rows and deletes its
  # files: in the trigger's job, after the marking action's transaction, or
  # through `AshStorage.Operations.purge_marked/2`.

  require Ash.Query
  require Logger

  alias AshStorage.Pipeline.{BlobKey, Lock, Scope, Target}

  @type deletion :: {module(), AshStorage.Service.Context.t(), String.t()}

  @doc """
  Whether a row of any attachment resource of `blob`'s resource, in the
  scope's tenant, still references `blob`, whether or not the caller may
  read it. `attachment_resources` saves looking them up for each of many
  blobs.
  """
  @spec referenced?(struct(), Scope.t(), [Ash.Resource.t()] | nil) ::
          {:ok, boolean()} | {:error, term()}
  def referenced?(blob, %Scope{} = scope, attachment_resources \\ nil) do
    (attachment_resources || AshStorage.BlobResource.Info.attachment_resources(blob.__struct__))
    |> Enum.reduce_while({:ok, false}, fn attachment_resource, {:ok, false} ->
      case referenced_in?(attachment_resource, blob, scope) do
        {:ok, false} -> {:cont, {:ok, false}}
        other -> {:halt, other}
      end
    end)
  end

  @doc """
  For a blob that may have lost its last attachment row: takes the lock on
  its row, then looks for rows that still reference it, and marks the blob
  for purge when there are none. The lock makes a second remover wait for
  the first one's commit, so it sees that row gone.
  """
  @spec release(struct(), Scope.t()) :: {:ok, :marked, struct()} | {:ok, :kept} | {:error, term()}
  def release(blob, %Scope{} = scope) do
    with {:ok, blob} <- Lock.blob(blob, scope),
         {:ok, false} <- referenced?(blob, scope),
         {:ok, blob} <- mark(blob, scope) do
      {:ok, :marked, blob}
    else
      {:ok, true} -> {:ok, :kept}
      {:error, :blob_not_found} -> {:ok, :kept}
      {:error, _} = error -> error
    end
  end

  defp referenced_in?(attachment_resource, blob, scope) do
    blob_id = BlobKey.value(blob)

    attachment_resource
    |> Ash.Query.filter(blob_id == ^blob_id)
    |> Ash.Query.limit(1)
    # The answer decides whether the blob is deleted and never reaches the
    # caller. A read policy that hid another record's row would make the
    # library delete a blob that row still points at.
    |> Ash.read(Scope.to_opts(scope, action: :read_attachments, authorize?: false))
    |> case do
      {:ok, rows} -> {:ok, rows != []}
      {:error, _} = error -> error
    end
  end

  @doc """
  Destroys the variant rows of `blob` and returns one deletion per row. A
  variant's row references its source, so it has to go first. A variant that
  an attachment row references is kept.
  """
  @spec destroy_variants(struct(), Scope.t(), Target.t() | nil) ::
          {:ok, [deletion()]} | {:error, term()}
  def destroy_variants(blob, %Scope{} = scope, target \\ nil) do
    with {:ok, blob} <-
           Ash.load(
             blob,
             [all_variants: Scope.related(scope, blob.__struct__)],
             Scope.to_opts(scope, action: :read_blobs)
           ) do
      Enum.reduce_while(blob.all_variants, {:ok, []}, fn variant, {:ok, acc} ->
        case destroy_variant(variant, scope, target) do
          {:ok, deletions} -> {:cont, {:ok, acc ++ deletions}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp destroy_variant(variant, scope, target) do
    with {:ok, false} <- referenced?(variant, scope),
         {:ok, deletions} <- delete_or_defer(variant, scope, target),
         {:ok, _} <-
           Ash.destroy(
             variant,
             Scope.to_opts(scope, action: :destroy_blob, return_destroyed?: true)
           ) do
      {:ok, deletions}
    else
      {:ok, true} -> {:ok, []}
      {:error, _} = error -> error
    end
  end

  @doc """
  For a blob whose row is about to be destroyed: where the data layer has
  transactions, returns the deletion of its file, to run once the row is
  gone, so that a row that can't be destroyed keeps its file and a file that
  can't be deleted rolls the destroy back. Where it has none, nothing could
  be rolled back, so the file is deleted now, before the row: a file that
  can't be deleted fails the purge with the row still there. A blob whose
  service cannot be resolved by the name on its row fails with that error,
  and its row stays.
  """
  @spec delete_or_defer(struct(), Scope.t(), Target.t() | nil) ::
          {:ok, [deletion()]} | {:error, term()}
  def delete_or_defer(blob, %Scope{} = scope, target \\ nil) do
    with {:ok, deletion} <- deletion(blob, scope, target) do
      if Ash.DataLayer.data_layer_can?(blob.__struct__, :transact) do
        {:ok, [deletion]}
      else
        with :ok <- delete_purged(deletion, blob), do: {:ok, []}
      end
    end
  end

  @doc """
  Deletes one file, with an error that names its key and service, since
  where the data layer has no transactions the log may be all that is left.
  """
  @spec delete_file(deletion()) :: :ok | {:error, String.t()}
  def delete_file({service_mod, ctx, key}) do
    case service_mod.delete(key, ctx) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error,
         "could not delete the file #{inspect(key)} from #{inspect(service_mod)}: " <>
           if(is_exception(reason), do: Exception.message(reason), else: inspect(reason))}
    end
  end

  @doc """
  Deletes one file of the purge of `blob`. A failure is logged with what
  `delete_file/1` says, and is `AshStorage.Error.PurgeRefused`, reason
  `:file_not_deleted`, which names the blob and not the service's error.
  """
  @spec delete_purged(deletion(), struct()) :: :ok | {:error, AshStorage.Error.PurgeRefused.t()}
  def delete_purged(deletion, blob) do
    with {:error, message} <- delete_file(deletion) do
      Logger.warning(
        "AshStorage could not delete a file of the blob #{inspect(BlobKey.value(blob))} of " <>
          "#{inspect(blob.__struct__)} it purges: " <> message
      )

      {:error,
       %AshStorage.Error.PurgeRefused{blob_id: BlobKey.value(blob), reason: :file_not_deleted}}
    end
  end

  @doc """
  Puts a blob back to `:stored` that is `:purging` while an attachment row
  references it: the purge refuses such a blob every time. Anything else is
  `:unchanged` and not written to. Both conditions are checked under the lock
  on the blob's row, in a transaction of its own unless one is open. Logs
  what it restored, and logs and returns an error instead of raising.
  """
  @spec restore(struct(), Scope.t()) :: {:ok, :restored} | :unchanged | {:error, term()}
  def restore(blob, %Scope{} = scope) do
    case Ash.DataLayer.transaction(blob.__struct__, fn -> put_back(blob, scope) end) do
      {:ok, {:ok, %{state: :stored}}} ->
        Logger.warning(
          "AshStorage restored the blob #{inspect(BlobKey.value(blob))} of " <>
            "#{inspect(blob.__struct__)}: it was marked for purge while attachment rows " <>
            "reference it"
        )

        {:ok, :restored}

      {:ok, {:error, :blob_not_found}} ->
        :unchanged

      {:ok, {:error, reason} = error} ->
        log_restore_error(blob, reason, error)

      {:error, reason} = error ->
        log_restore_error(blob, reason, error)

      _ ->
        :unchanged
    end
  rescue
    exception -> log_restore_error(blob, exception, {:error, exception})
  end

  defp put_back(blob, scope) do
    with {:ok, blob} <- Lock.blob(blob, scope),
         true <- restorable?(blob, scope) do
      AshStorage.Pipeline.Rows.update_blob(
        blob,
        :update_blob,
        %{state: :stored},
        Scope.to_opts(scope, authorize?: false)
      )
    end
  end

  defp restorable?(%{state: :purging} = blob, scope), do: referenced?(blob, scope) == {:ok, true}
  defp restorable?(_blob, _scope), do: false

  defp log_restore_error(blob, reason, result) do
    Logger.warning(
      "AshStorage could not restore the blob #{inspect(BlobKey.value(blob))} of " <>
        "#{inspect(blob.__struct__)}: #{inspect(reason)}"
    )

    result
  end

  @doc """
  Runs `:purge_blob` on each blob and counts what happened, without raising:
  `purged`, `restored` (refused because an attachment row references it, and
  back in `:stored`, or put back meanwhile and no longer marked), and
  `errors`, one `{blob_id, reason}` per blob that is left, each also
  logged.
  """
  @spec execute([struct()], Scope.t(), Target.t() | nil) :: %{
          purged: non_neg_integer(),
          restored: non_neg_integer(),
          errors: [{term(), term()}]
        }
  def execute(blobs, %Scope{} = scope, target \\ nil) do
    Enum.reduce(blobs, %{purged: 0, restored: 0, errors: []}, fn blob, acc ->
      case purge(blob, scope, target) do
        :purged -> %{acc | purged: acc.purged + 1}
        :restored -> %{acc | restored: acc.restored + 1}
        {:error, reason} -> %{acc | errors: acc.errors ++ [{BlobKey.value(blob), reason}]}
      end
    end)
  end

  # A failure is told apart by the blob's state afterwards, not by the
  # error's text: a refused blob is no longer `:purging`, whether the refusal
  # put it back or an attach did before
  defp purge(blob, scope, target) do
    case Ash.destroy(blob, purge_opts(scope, target)) do
      :ok ->
        :purged

      {:error, reason} ->
        case reread(blob, scope) do
          {:ok, %{state: state}} when state != :purging ->
            :restored

          _ ->
            log_purge_error(blob, Ash.Error.to_ash_error(reason))
            {:error, reason}
        end
    end
  rescue
    exception ->
      log_purge_error(blob, exception)
      {:error, exception}
  end

  # The host's target goes in the private context, which Ash does not pass on
  # to nested calls, and where neither extensions nor logs read it
  defp purge_opts(scope, nil), do: Scope.to_opts(scope, action: :purge_blob)

  defp purge_opts(scope, target) do
    scope
    |> Scope.to_opts(action: :purge_blob)
    |> Keyword.update!(:context, &put_in(&1, [:private, :ash_storage_target], target))
  end

  defp log_purge_error(blob, exception) do
    Logger.warning(
      "AshStorage could not purge the blob #{inspect(BlobKey.value(blob))} of " <>
        "#{inspect(blob.__struct__)}: " <> Exception.message(exception)
    )
  end

  defp reread(blob, scope) do
    resource = blob.__struct__
    filter = [{BlobKey.name(resource), BlobKey.value(blob)}]

    resource
    |> Ash.Query.filter(^filter)
    |> Ash.read_one(Scope.to_opts(scope, action: :read_blobs, authorize?: false))
    |> case do
      {:ok, nil} -> {:error, :blob_not_found}
      other -> other
    end
  end

  @doc """
  Removes a blob that a failed attach created, once the action's
  transaction has ended: releases it, so that a blob the record has after
  all (where the data layer could not roll the link back) is kept, and runs
  `:purge_blob` on it at once, also where an AshOban trigger would. Never
  raises; what fails is logged, and the blob is left to
  `AshStorage.Operations.purge_marked/2` or the sweep.
  """
  @spec discard(struct(), Scope.t(), Target.t()) :: :ok
  def discard(blob, %Scope{} = scope, %Target{} = target) do
    case release(blob, scope) do
      {:ok, :marked, blob} -> execute([blob], scope, target)
      {:ok, :kept} -> :ok
      {:error, reason} -> log_discard_error(blob, reason)
    end

    :ok
  rescue
    exception -> log_discard_error(blob, exception)
  end

  @doc """
  Deletes the files of a blob that a failed attach created, and of its
  variants, while a transaction is open, which removes or keeps the rows.
  Never raises; a file that cannot be deleted is logged.
  """
  @spec discard_files(struct(), Scope.t(), Target.t()) :: :ok
  def discard_files(blob, %Scope{} = scope, %Target{} = target) do
    for discarded <- variants(blob, scope) ++ [blob] do
      with {:ok, deletion} <- deletion(discarded, scope, target),
           :ok <- delete_file(deletion) do
        :ok
      else
        {:error, reason} -> log_discard_error(blob, reason)
      end
    end

    :ok
  rescue
    exception -> log_discard_error(blob, exception)
  end

  # A transaction that a failed statement aborted reads nothing more; then
  # only the file of the blob itself is known
  defp variants(blob, scope) do
    case Ash.load(
           blob,
           [all_variants: Scope.related(scope, blob.__struct__)],
           Scope.to_opts(scope, action: :read_blobs, authorize?: false)
         ) do
      {:ok, %{all_variants: variants}} -> variants
      _ -> []
    end
  end

  defp log_discard_error(blob, reason) do
    message =
      cond do
        is_exception(reason) -> Exception.message(reason)
        is_binary(reason) -> reason
        true -> inspect(reason)
      end

    Logger.warning(
      "AshStorage could not remove the blob #{inspect(BlobKey.value(blob))} of " <>
        "#{inspect(blob.__struct__)} that a failed attach created: " <> message
    )
  end

  @doc "Moves `blob` to `:purging`, for the `:purge_blob` job to remove it."
  @spec mark(struct(), Scope.t()) :: {:ok, struct()} | {:error, term()}
  def mark(blob, %Scope{} = scope) do
    AshStorage.Pipeline.Rows.update_blob(
      blob,
      :mark_for_purge,
      %{state: :purging},
      Scope.to_opts(scope)
    )
  end

  # The file of `blob`, with the service its row names
  defp deletion(blob, scope, target) do
    with {:ok, {service_mod, ctx}} <- AshStorage.Pipeline.Service.for_blob(blob, scope, target) do
      {:ok, {service_mod, ctx, blob.key}}
    end
  end
end
