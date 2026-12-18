defmodule AshStorage.BlobResource.Changes.GenerateVariant do
  @moduledoc false
  # A change that generates the variant of the variant row it runs on.
  #
  # Used by the `:generate_variant` action, which the AshOban trigger of that
  # name runs for each variant row that is due. Resolves the variant's module
  # and options from the declarations of the attachments that hold its source
  # blob now, claims the row and generates the variant. A failure returns an
  # error, for AshOban to retry the job, and puts the row back to `:pending`;
  # on the job's last attempt the row becomes `:failed` instead.
  use Ash.Resource.Change

  alias AshStorage.Pipeline.Scope

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.after_action(changeset, fn changeset, row ->
      scope = Scope.from_change(changeset, context)

      case AshStorage.Pipeline.VariantJob.run(row, scope, last_attempt?(changeset.context)) do
        :ok -> {:ok, row}
        {:error, _} = error -> error
      end
    end)
  end

  # AshOban puts the job in the context, under `:shared` when the trigger
  # shares it
  defp last_attempt?(context) do
    case get_in(context, [:ash_oban, :job]) || get_in(context, [:shared, :ash_oban, :job]) do
      %{attempt: attempt, max_attempts: max_attempts} -> attempt >= max_attempts
      _ -> false
    end
  end
end
