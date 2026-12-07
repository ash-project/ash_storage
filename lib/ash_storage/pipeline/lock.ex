defmodule AshStorage.Pipeline.Lock do
  @moduledoc false
  # Whoever removes a blob's last attachment row and whoever links a blob to
  # a record take the lock on the blob's row first, so that they see each
  # other's committed work: the second remover sees that the first one's row
  # is gone, and a linker sees that the blob is about to be purged. An attach
  # to a `has_one_attached` of an existing record takes the lock on the
  # record's row, so that concurrent attaches replace one another in turn.
  # It reads the row through the record's primary read; a resource without
  # one, or whose primary read needs an argument, gets no lock and no order.
  # A dependent destroy locks the blob before the record, the other way
  # round, so it and an attach on one record can deadlock; Postgres then
  # aborts one of them.

  require Ash.Query

  alias AshStorage.Pipeline.{BlobKey, Scope}

  @doc """
  Reads `blob` again, with a lock on its row until the transaction ends
  where the data layer can lock rows. Elsewhere (ETS, Mnesia) it is a plain
  read. A blob that is gone is `{:error, :blob_not_found}`.
  """
  @spec blob(struct(), Scope.t()) :: {:ok, struct()} | {:error, term()}
  def blob(blob, %Scope{} = scope) do
    resource = blob.__struct__
    filter = [{BlobKey.name(resource), BlobKey.value(blob)}]

    resource
    |> Ash.Query.filter(^filter)
    |> lock(resource)
    |> Ash.read_one(Scope.to_opts(scope, action: :read_blobs, authorize?: false))
    |> case do
      {:ok, nil} -> {:error, :blob_not_found}
      {:ok, blob} -> {:ok, blob}
      {:error, _} = error -> error
    end
  end

  @doc """
  Reads `record` again with a lock on its row until the transaction ends,
  where the data layer can lock rows and the resource's primary read needs
  no argument; otherwise it does nothing. A record the read does not find is
  left to the action that writes it.
  """
  @spec record(struct(), Scope.t()) :: :ok | {:error, term()}
  def record(record, %Scope{} = scope) do
    resource = record.__struct__

    if Ash.DataLayer.data_layer_can?(resource, {:lock, :for_update}) and plain_read?(resource) do
      filter = record |> Map.take(Ash.Resource.Info.primary_key(resource)) |> Map.to_list()

      resource
      |> Ash.Query.filter(^filter)
      |> Ash.Query.lock(:for_update)
      |> Ash.read_one(Scope.to_opts(scope, authorize?: false))
      |> case do
        {:ok, _} -> :ok
        {:error, _} = error -> error
      end
    else
      :ok
    end
  end

  # A primary read that needs no argument
  defp plain_read?(resource) do
    case Ash.Resource.Info.primary_action(resource, :read) do
      nil -> false
      action -> not Enum.any?(action.arguments, &(not &1.allow_nil? and is_nil(&1.default)))
    end
  end

  defp lock(query, resource) do
    if Ash.DataLayer.data_layer_can?(resource, {:lock, :for_update}),
      do: Ash.Query.lock(query, :for_update),
      else: query
  end
end
