defmodule AshStorage.Pipeline.Sweep do
  @moduledoc false
  # `AshStorage.Operations.sweep/2`: purges what is marked, then marks and
  # purges the blobs no attachment row references once their grace period
  # has passed.

  require Ash.Query

  alias AshStorage.BlobResource.Info
  alias AshStorage.Pipeline.{BlobKey, Purge, Scope, Triggers}

  @type counts :: %{
          purging: non_neg_integer(),
          unattached: non_neg_integer(),
          marked: non_neg_integer(),
          purged: non_neg_integer(),
          restored: non_neg_integer(),
          errors: [{term(), term()}]
        }

  @spec run(Ash.Resource.t(), keyword()) :: {:ok, counts()} | {:error, term()}
  def run(blob_resource, opts) do
    {limit, opts} = Keyword.pop(opts, :limit, 1_000)
    {dry_run?, opts} = Keyword.pop(opts, :dry_run?, false)
    scope = Scope.from_opts(opts)
    attachment_resources = Info.attachment_resources(blob_resource)

    with :ok <- check_tenancy(blob_resource, attachment_resources, "sweep"),
         {:ok, marked} <- purge_marked(blob_resource, opts, limit, dry_run?, scope),
         {:ok, unattached} <- unattached(blob_resource, attachment_resources, scope, limit) do
      if dry_run? do
        {:ok, %{marked | unattached: length(unattached)}}
      else
        {:ok, sweep(unattached, %{marked | unattached: length(unattached)}, scope)}
      end
    end
  end

  @doc """
  A call for one tenant reads the attachment rows of that tenant only, so a
  blob resource and its attachment resources have to agree on tenancy.
  `verb` names what is refused in the error.
  """
  @spec check_tenancy(Ash.Resource.t(), [Ash.Resource.t()], String.t()) ::
          :ok | {:error, AshStorage.Error.Invalid.t()}
  def check_tenancy(blob_resource, attachment_resources, verb) do
    strategy = Ash.Resource.Info.multitenancy_strategy(blob_resource)

    case Enum.find(
           attachment_resources,
           &(Ash.Resource.Info.multitenancy_strategy(&1) != strategy)
         ) do
      nil ->
        :ok

      other ->
        {:error,
         %AshStorage.Error.Invalid{
           operation: if(verb == "sweep", do: :sweep, else: :prune_variants),
           reason:
             {:tenancy_mismatch,
              "the attachment resource #{inspect(other)} of #{inspect(blob_resource)} is " <>
                "multitenant by #{inspect(Ash.Resource.Info.multitenancy_strategy(other))} " <>
                "and the blob resource by #{inspect(strategy)}, so the #{verb} could not " <>
                "see every row that references a blob"}
         }}
    end
  end

  defp purge_marked(blob_resource, _opts, limit, true, scope) do
    blob_resource
    |> Ash.Query.filter(state == :purging)
    |> Ash.Query.limit(limit)
    |> Ash.read(Scope.to_opts(scope, action: :read_blobs))
    |> case do
      {:ok, blobs} -> {:ok, counts(length(blobs), 0, 0, [])}
      {:error, _} = error -> error
    end
  end

  defp purge_marked(blob_resource, opts, limit, false, _scope) do
    with {:ok, result} <-
           AshStorage.Operations.purge_marked(blob_resource, Keyword.put(opts, :limit, limit)) do
      found = result.purged + result.restored + length(result.errors)
      {:ok, counts(found, result.purged, result.restored, result.errors)}
    end
  end

  defp counts(purging, purged, restored, errors) do
    %{
      purging: purging,
      unattached: 0,
      marked: 0,
      purged: purged,
      restored: restored,
      errors: errors
    }
  end

  # Oldest first. Where the data layer can, the query decides; ETS and
  # Mnesia lose the tenant in an unrelated `exists`, so there the candidates
  # are read by state and age and each is looked up in the attachment
  # resources found once for the whole call.
  defp unattached(blob_resource, attachment_resources, scope, limit) do
    read_opts = Scope.to_opts(scope, action: :read_blobs)

    if in_database?(blob_resource) do
      blob_resource
      |> Ash.Query.filter(sweepable)
      |> Ash.Query.sort(updated_at: :asc)
      |> Ash.Query.limit(limit)
      |> Ash.read(read_opts)
    else
      {amount, unit} = Info.grace_period(blob_resource)

      with {:ok, candidates} <-
             blob_resource
             |> Ash.Query.filter(
               is_nil(variant_of_blob_id) and state != :purging and
                 updated_at < ago(^amount, ^unit)
             )
             |> Ash.Query.sort(updated_at: :asc)
             |> Ash.read(read_opts) do
        unreferenced(candidates, attachment_resources, scope, limit)
      end
    end
  end

  defp in_database?(resource) do
    Ash.DataLayer.data_layer(resource) not in [Ash.DataLayer.Ets, Ash.DataLayer.Mnesia] and
      Ash.DataLayer.data_layer_can?(resource, {:exists, :unrelated})
  end

  defp unreferenced(candidates, attachment_resources, scope, limit) do
    Enum.reduce_while(candidates, {:ok, []}, fn
      _blob, {:ok, found} when length(found) >= limit ->
        {:halt, {:ok, found}}

      blob, {:ok, found} ->
        case Purge.referenced?(blob, scope, attachment_resources) do
          {:ok, false} -> {:cont, {:ok, found ++ [blob]}}
          {:ok, true} -> {:cont, {:ok, found}}
          {:error, _} = error -> {:halt, error}
        end
    end)
  end

  # `:sweep_blob` checks each blob again under its lock. What it marked is
  # left to the `:purge_blob` trigger's job where there is one, and purged
  # here otherwise, so that the result counts it.
  defp sweep(blobs, counts, scope) do
    {marked, errors} =
      Enum.reduce(blobs, {[], []}, fn blob, {marked, errors} ->
        case Ash.update(blob, %{}, sweep_opts(scope)) do
          {:ok, %{state: :purging} = blob} -> {marked ++ [blob], errors}
          {:ok, _kept} -> {marked, errors}
          {:error, reason} -> {marked, errors ++ [{BlobKey.value(blob), reason}]}
        end
      end)

    counts = %{counts | marked: length(marked), errors: counts.errors ++ errors}

    case marked do
      [blob | _] ->
        if Triggers.declared?(blob.__struct__, :purge_blob) do
          counts
        else
          result = Purge.execute(marked, scope)

          %{
            counts
            | purged: counts.purged + result.purged,
              restored: counts.restored + result.restored,
              errors: counts.errors ++ result.errors
          }
        end

      [] ->
        counts
    end
  end

  defp sweep_opts(scope) do
    scope
    |> Scope.to_opts(action: :sweep_blob)
    |> Keyword.update!(:context, &put_in(&1, [:private, :ash_storage_sweep?], true))
  end
end
