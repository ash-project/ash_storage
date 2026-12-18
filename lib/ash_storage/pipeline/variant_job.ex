defmodule AshStorage.Pipeline.VariantJob do
  @moduledoc false
  # The job of one variant row: resolves the variant's definition from the
  # declarations that reach its source blob now, and generates it through
  # `AshStorage.VariantGenerator`, which claims the row first.
  #
  # The declarations are read once per job. A `group` option, if one comes,
  # fits here: the job would take the definitions of the row's group from
  # the same declarations, claim the source's pending rows of that group and
  # generate them in turn, with no change to the stored state or the trigger.

  require Ash.Query

  alias AshStorage.Error.VariantUnavailable
  alias AshStorage.Pipeline.{BlobKey, Definitions, Scope}
  alias AshStorage.VariantDefinition
  alias AshStorage.VariantGenerator

  @doc """
  Generates the variant of `row`. `last_attempt?` says whether a failure is
  the job's last: then the row becomes `:failed`, otherwise it goes back to
  `:pending` and the error is returned, for the job to be tried again.

  A row whose source is gone, that another call has claimed, or that is no
  longer due is left alone. One that no declaration reaching its source
  declares any more becomes `:failed`; one whose definition no longer
  accepts the source becomes `:not_applicable`.
  """
  @spec run(struct(), Scope.t(), boolean()) :: :ok | {:error, term()}
  def run(row, %Scope{} = scope, last_attempt?) do
    with {:ok, source} when not is_nil(source) <- source(row, scope),
         {:ok, declarations} <- Definitions.for_blob(source, scope) do
      case find(declarations, row) do
        nil ->
          settle(row, :failed, "no attachment that holds the source declares this variant", scope)

        {host, attachment, variant_def} ->
          {:ok, target} = AshStorage.Pipeline.resolve(host, attachment.name)
          mode = if last_attempt?, do: :last_job, else: :job

          case VariantGenerator.generate(source, variant_def, target, scope, mode) do
            {:ok, _variant} ->
              :ok

            {:error, reason} when reason in [:not_claimable, :claim_lost] ->
              :ok

            {:error, :not_accepted} ->
              settle(row, :not_applicable, nil, scope)

            {:error, reason} ->
              {:error, VariantUnavailable.from(reason, source, variant_def.name)}
          end
      end
    else
      # the source is gone; its purge removes the row
      {:ok, nil} -> :ok
      {:error, _} = error -> error
    end
  end

  defp source(%resource{} = row, scope) do
    filter = [{BlobKey.name(resource), row.variant_of_blob_id}]

    resource
    |> Ash.Query.filter(^filter)
    |> Ash.read_one(Scope.to_opts(scope, action: :read_blobs, authorize?: false))
  end

  # The first declaration with the row's name and digest
  defp find(declarations, row) do
    Enum.find_value(declarations, fn {host, attachment} ->
      Enum.find_value(attachment.variants || [], fn variant_def ->
        if to_string(variant_def.name) == row.variant_name and
             VariantDefinition.digest(variant_def) == row.variant_digest,
           do: {host, attachment, variant_def}
      end)
    end)
  end

  defp settle(row, status, reason, scope) do
    case VariantGenerator.settle(row, status, reason, scope) do
      {:ok, _} -> :ok
      {:error, :blob_not_found} -> :ok
      {:error, _} = error -> error
    end
  end
end
