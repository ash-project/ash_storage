defmodule Mix.Tasks.AshStorage.Variants.Prune do
  @shortdoc "Removes the variants that no declaration produces any more"

  @moduledoc """
  Runs `AshStorage.Operations.prune_variants/2` on a blob resource.

      $ mix ash_storage.variants.prune MyApp.Storage.Blob [--limit N] [--dry-run] [--tenant T]

  The task starts the application and removes the variants whose name and
  digest no attachment that holds their source declares any more, with
  their files. Run it after a deploy has finished, not during one. It
  prints the counts and one line per variant that could not be marked or
  purged, and exits with a non-zero status when there was such a variant.

  See [Purging and cleanup](purging-and-cleanup.md).

  ## Options

  - `--limit` - how many stale variants to take (default: 1000)
  - `--dry-run` - count the stale variants without changing anything
  - `--tenant` - the tenant to prune, as a string; one run prunes one tenant
  """
  use Mix.Task

  @requirements ["app.start"]

  @switches [limit: :integer, dry_run: :boolean, tenant: :string]

  @impl Mix.Task
  def run(argv) do
    {opts, args, invalid} = OptionParser.parse(argv, strict: @switches)

    if invalid != [] do
      Mix.raise("Invalid options: #{Enum.map_join(invalid, ", ", &elem(&1, 0))}")
    end

    blob_resource =
      case args do
        [name] ->
          blob_resource!(name)

        _ ->
          Mix.raise(
            "Usage: mix ash_storage.variants.prune BLOB_RESOURCE [--limit N] [--dry-run] [--tenant T]"
          )
      end

    prune_opts =
      [dry_run?: Keyword.get(opts, :dry_run, false)]
      |> put_present(:limit, opts[:limit])
      |> put_present(:tenant, opts[:tenant])

    case AshStorage.Operations.prune_variants(blob_resource, prune_opts) do
      {:ok, counts} ->
        report(blob_resource, counts, prune_opts[:dry_run?])

      {:error, error} ->
        Mix.raise("Could not prune the variants of #{inspect(blob_resource)}: #{message(error)}")
    end
  end

  defp blob_resource!(name) do
    module = Module.concat([name])

    cond do
      not match?({:module, _}, Code.ensure_compiled(module)) ->
        Mix.raise("Could not find the module #{inspect(module)}")

      not (Ash.Resource.Info.resource?(module) and
               AshStorage.BlobResource in Spark.extensions(module)) ->
        Mix.raise(
          "#{inspect(module)} is not a blob resource: it does not use the " <>
            "AshStorage.BlobResource extension"
        )

      true ->
        module
    end
  end

  defp put_present(opts, _key, nil), do: opts
  defp put_present(opts, key, value), do: Keyword.put(opts, key, value)

  defp report(blob_resource, counts, dry_run?) do
    shell = Mix.shell()

    if dry_run? do
      shell.info("""
      #{inspect(blob_resource)}, dry run:
        stale variants: #{counts.stale}\
      """)
    else
      shell.info("""
      #{inspect(blob_resource)}:
        stale variants: #{counts.stale}
        purged: #{counts.purged}
        restored: #{counts.restored}
        errors: #{length(counts.errors)}\
      """)
    end

    for {blob_id, reason} <- counts.errors do
      shell.error("  #{blob_id}: #{message(reason)}")
    end

    if counts.errors != [] do
      Mix.raise("#{length(counts.errors)} variant(s) could not be pruned; see above")
    end
  end

  defp message(error) when is_exception(error), do: Exception.message(error)
  defp message(error) when is_binary(error), do: error
  defp message(error), do: inspect(error)
end
