defmodule Mix.Tasks.AshStorage.Sweep do
  @shortdoc "Purges the blobs no attachment row references once their grace period has passed"

  @moduledoc """
  Runs `AshStorage.Operations.sweep/2` on a blob resource.

      $ mix ash_storage.sweep MyApp.Storage.Blob [--limit N] [--dry-run] [--tenant T]

  The task starts the application, purges the blobs already marked for
  purge, then marks and purges the blobs that no attachment row references
  once their `updated_at` is older than the blob resource's `grace_period`.
  It prints the counts and one line per blob that could not be marked or
  purged, and exits with a non-zero status when there was such a blob.

  See [Purging and cleanup](purging-and-cleanup.md).

  ## Options

  - `--limit` - how many blobs each of the two passes takes (default: 1000)
  - `--dry-run` - count the blobs without changing anything
  - `--tenant` - the tenant to sweep, as a string; one run sweeps one tenant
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
            "Usage: mix ash_storage.sweep BLOB_RESOURCE [--limit N] [--dry-run] [--tenant T]"
          )
      end

    sweep_opts =
      [dry_run?: Keyword.get(opts, :dry_run, false)]
      |> put_present(:limit, opts[:limit])
      |> put_present(:tenant, opts[:tenant])

    case AshStorage.Operations.sweep(blob_resource, sweep_opts) do
      {:ok, counts} ->
        report(blob_resource, counts, sweep_opts[:dry_run?])

      {:error, error} ->
        Mix.raise("Could not sweep #{inspect(blob_resource)}: #{message(error)}")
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
        marked for purge: #{counts.purging}
        unattached past the grace period: #{counts.unattached}\
      """)
    else
      shell.info("""
      #{inspect(blob_resource)}:
        marked for purge: #{counts.purging}
        unattached past the grace period: #{counts.unattached}
        marked by this run: #{counts.marked}
        purged: #{counts.purged}
        restored: #{counts.restored}
        errors: #{length(counts.errors)}\
      """)
    end

    for {blob_id, reason} <- counts.errors do
      shell.error("  #{blob_id}: #{message(reason)}")
    end

    if counts.errors != [] do
      Mix.raise("#{length(counts.errors)} blob(s) could not be swept; see above")
    end
  end

  defp message(error) when is_exception(error), do: Exception.message(error)
  defp message(error) when is_binary(error), do: error
  defp message(error), do: inspect(error)
end
