defmodule AshStorage.Pipeline.Triggers do
  @moduledoc false
  # The AshOban triggers AshStorage enqueues its jobs on, found by name:
  # `:purge_blob`, `:run_pending_analyzers` and `:generate_variant`. Each
  # runs the action of its name, which the blob resource's compile checks.
  # Other triggers on these actions, under other names, are the
  # application's, and the library does not enqueue on them.

  # ash_oban is optional: without it no trigger is declared
  @compile {:no_warn_undefined, {AshOban.Info, :oban_trigger, 2}}

  @doc "Whether `blob_resource` has an AshOban trigger named `name`."
  @spec declared?(Ash.Resource.t(), atom()) :: boolean()
  def declared?(blob_resource, name) do
    Code.ensure_loaded?(AshOban.Info) and
      AshOban.Info.oban_trigger(blob_resource, name) != nil
  end

  @doc """
  Whether an action runs as the job of the trigger named `name`, by the
  mark AshOban puts in the context of the changeset it runs, in its
  private context or, where the trigger shares it, in the shared one. Where
  the context also holds the job, its worker must be the trigger's, so
  that another trigger on the same action does not count.
  """
  @spec job?(map(), Ash.Resource.t(), atom()) :: boolean()
  def job?(context, blob_resource, name) do
    marked? =
      get_in(context, [:private, :ash_oban?]) == true or
        get_in(context, [:shared, :private, :ash_oban?]) == true

    marked? and declared?(blob_resource, name) and
      worker?(job(context), AshOban.Info.oban_trigger(blob_resource, name))
  end

  defp job(context) do
    get_in(context, [:ash_oban, :job]) || get_in(context, [:shared, :ash_oban, :job])
  end

  defp worker?(%{worker: worker}, %{worker: trigger_worker}) when is_binary(worker),
    do: worker in [inspect(trigger_worker), to_string(trigger_worker)]

  defp worker?(_job, _trigger), do: true
end
