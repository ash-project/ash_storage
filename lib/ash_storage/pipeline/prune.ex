defmodule AshStorage.Pipeline.Prune do
  @moduledoc false
  # `AshStorage.Operations.prune_variants/2`: removes the variant rows whose
  # name and digest no declaration produces any more.
  #
  # Only a source that an attachment row references is judged; one with no
  # row is the sweep's. The declarations of a source are those of the
  # attachments whose rows reference it, found from the code that is loaded,
  # so a row of an attachment or a host no longer declared counts for
  # nothing, and its source's variants are stale. A host that an attachment
  # resource lists but that is not a storage host of it fails the whole call
  # before anything is read: it would otherwise look like a host that
  # declares nothing.
  #
  # The variant rows are read in pages by key until `:limit` stale ones are
  # found or the rows end, so that current rows first in the table do not
  # hide stale ones behind them. A variant that an attachment row references
  # is never removed, so it is not counted either. Each stale one is checked
  # again and marked for purge under the lock on its source's row, which an
  # attach takes when it links: a variant that became current before the
  # mark is kept. One that becomes current after it is put back by the
  # attach, under the same lock, and its purge, finding it no longer marked,
  # leaves it and counts it as restored. The marked rows go through the purge
  # the sweep uses.

  # ash_oban is optional: a trigger exists only where it is present
  @compile {:no_warn_undefined, {AshOban, :run_trigger, 3}}

  require Ash.Query

  alias AshStorage.BlobResource.Info
  alias AshStorage.Pipeline.{BlobKey, Definitions, Lock, Purge, Scope, Sweep, Triggers}

  @type counts :: %{
          stale: non_neg_integer(),
          purged: non_neg_integer(),
          restored: non_neg_integer(),
          errors: [{term(), term()}]
        }

  # The fewest rows a page reads, so that a small limit does not read one
  # row at a time
  @min_page 100

  @spec run(Ash.Resource.t(), keyword()) :: {:ok, counts()} | {:error, term()}
  def run(blob_resource, opts) do
    {limit, opts} = Keyword.pop(opts, :limit, 1_000)
    {dry_run?, opts} = Keyword.pop(opts, :dry_run?, false)
    scope = Scope.from_opts(opts)
    attachment_resources = Info.attachment_resources(blob_resource)

    with :ok <- Sweep.check_tenancy(blob_resource, attachment_resources, "prune"),
         :ok <- Definitions.check_hosts(blob_resource),
         {:ok, stale} <- stale(blob_resource, scope, limit) do
      counts = %{stale: length(stale), purged: 0, restored: 0, errors: []}
      if dry_run?, do: {:ok, counts}, else: {:ok, prune(stale, counts, scope)}
    end
  end

  # Pages through the variant rows by key, judging each source once
  defp stale(blob_resource, scope, limit) do
    page_size = max(limit, @min_page)
    key = BlobKey.name(blob_resource)
    collect(blob_resource, key, nil, page_size, limit, scope, {[], %{}})
  end

  defp collect(_resource, _key, _after, _page_size, limit, _scope, {found, _judged})
       when length(found) >= limit,
       do: {:ok, Enum.take(found, limit)}

  defp collect(resource, key, after_key, page_size, limit, scope, {found, judged}) do
    with {:ok, rows} <- page(resource, key, after_key, page_size, scope),
         {:ok, found, judged} <- judge_all(rows, found, judged, scope) do
      if length(rows) < page_size do
        {:ok, Enum.take(found, limit)}
      else
        last = rows |> List.last() |> Map.get(key)
        collect(resource, key, last, page_size, limit, scope, {found, judged})
      end
    end
  end

  defp page(resource, key, after_key, page_size, scope) do
    resource
    |> Ash.Query.filter(not is_nil(variant_of_blob_id))
    |> after_key(key, after_key)
    |> Ash.Query.sort([{key, :asc}])
    |> Ash.Query.limit(page_size)
    |> Ash.read(Scope.to_opts(scope, action: :read_blobs))
  end

  defp after_key(query, _key, nil), do: query
  defp after_key(query, key, value), do: Ash.Query.filter(query, ^[{key, [greater_than: value]}])

  defp judge_all(rows, found, judged, scope) do
    Enum.reduce_while(rows, {:ok, found, judged}, fn row, {:ok, found, judged} ->
      case current(row, judged, scope) do
        {:ok, :skip, judged} -> {:cont, {:ok, found, judged}}
        {:ok, set, judged} -> add_stale(found, row, set, judged, scope)
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # A variant that an attachment row references is kept at the mark, so it
  # is not taken here either: it would use up `:limit` on every call
  defp add_stale(found, row, set, judged, scope) do
    if candidate?(row) and not MapSet.member?(set, {row.variant_name, row.variant_digest}) do
      case Purge.referenced?(row, scope) do
        {:ok, false} -> {:cont, {:ok, found ++ [row], judged}}
        {:ok, true} -> {:cont, {:ok, found, judged}}
        {:error, _} = error -> {:halt, error}
      end
    else
      {:cont, {:ok, found, judged}}
    end
  end

  # The `{name, digest}` pairs the declarations that hold the variant's
  # source produce, or `:skip` for a source no attachment row references
  defp current(row, judged, scope) do
    source_id = row.variant_of_blob_id

    case Map.fetch(judged, source_id) do
      {:ok, set} ->
        {:ok, set, judged}

      :error ->
        with {:ok, set} <- produced(source(row), scope) do
          {:ok, set, Map.put(judged, source_id, set)}
        end
    end
  end

  defp source(%resource{} = row),
    do: struct(resource, [{BlobKey.name(resource), row.variant_of_blob_id}])

  defp produced(source, scope) do
    with {:ok, true} <- Purge.referenced?(source, scope),
         {:ok, declarations} <- Definitions.for_blob(source, scope) do
      {:ok,
       MapSet.new(
         for {_host, attachment} <- declarations,
             variant <- attachment.variants || [] do
           {to_string(variant.name), AshStorage.VariantDefinition.digest(variant)}
         end
       )}
    else
      {:ok, false} -> {:ok, :skip}
      {:error, _} = error -> error
    end
  end

  # A variant being generated is kept until its claim has timed out
  defp candidate?(%{variant_status: :processing} = row), do: expired?(row)
  defp candidate?(_row), do: true

  defp expired?(row) do
    timeout = row.__struct__ |> Info.variant_timeout() |> Info.seconds()
    DateTime.diff(DateTime.utc_now(), as_datetime(row.updated_at), :second) >= timeout
  end

  defp as_datetime(%DateTime{} = datetime), do: datetime
  defp as_datetime(%NaiveDateTime{} = naive), do: DateTime.from_naive!(naive, "Etc/UTC")

  # Marks each stale variant under its source's lock, then purges the marked
  # ones as the sweep does: left to the `:purge_blob` trigger's jobs, which
  # the mark enqueues, where there is one, purged here otherwise
  defp prune(stale, counts, scope) do
    {marked, errors} =
      Enum.reduce(stale, {[], []}, fn row, {marked, errors} ->
        case mark(row, scope) do
          {:ok, :marked, row} -> {marked ++ [row], errors}
          {:ok, :kept} -> {marked, errors}
          {:error, reason} -> {marked, errors ++ [{BlobKey.value(row), reason}]}
        end
      end)

    counts = %{counts | errors: errors}

    case marked do
      [row | _] ->
        if Triggers.declared?(row.__struct__, :purge_blob) do
          counts
        else
          result = Purge.execute(marked, scope)

          %{
            counts
            | purged: result.purged,
              restored: result.restored,
              errors: counts.errors ++ result.errors
          }
        end

      [] ->
        counts
    end
  end

  defp mark(row, scope) do
    case Ash.DataLayer.transaction(row.__struct__, fn -> mark_locked(row, scope) end) do
      {:ok, result} -> result
      {:error, _} = error -> error
    end
  end

  defp mark_locked(row, scope) do
    with {:ok, _source} <- Lock.blob(source(row), scope),
         {:ok, fresh} <- Lock.blob(row, scope),
         {:ok, set} when set != :skip <- produced(source(row), scope),
         {:ok, false} <- Purge.referenced?(fresh, scope),
         true <-
           candidate?(fresh) and
             not MapSet.member?(set, {fresh.variant_name, fresh.variant_digest}),
         {:ok, marked} <- Purge.mark(fresh, scope) do
      enqueue(marked, scope)
      {:ok, :marked, marked}
    else
      {:error, :blob_not_found} -> {:ok, :kept}
      {:error, _} = error -> error
      _ -> {:ok, :kept}
    end
  end

  # With a `:purge_blob` trigger the job is enqueued in the transaction that
  # marks the row, as the sweep does
  defp enqueue(row, scope) do
    if Triggers.declared?(row.__struct__, :purge_blob) do
      AshOban.run_trigger(row, :purge_blob, Scope.job_opts(scope, row.__struct__))
    end
  end
end
