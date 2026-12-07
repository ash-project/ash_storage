defmodule AshStorage.Pipeline.Lock do
  @moduledoc false
  # Whoever removes a blob's last attachment row and whoever links a blob to
  # a record take the lock on the blob's row first, so that they see each
  # other's committed work: the second remover sees that the first one's row
  # is gone, and a linker sees that the blob is about to be purged.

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

  defp lock(query, resource) do
    if Ash.DataLayer.data_layer_can?(resource, {:lock, :for_update}),
      do: Ash.Query.lock(query, :for_update),
      else: query
  end
end
