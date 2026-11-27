defmodule AshStorage.Verifiers.ValidateMultitenancy do
  @moduledoc false
  # A host without multitenancy over a blob or attachment resource that requires
  # a tenant works only for calls that pass one when they use those resources,
  # which nothing at compile time makes the application do. Reported as an
  # error from a verifier, which Spark prints as a compile warning.
  use Spark.Dsl.Verifier

  def verify(dsl_state) do
    attachments =
      AshStorage.Info.has_one_attachments(dsl_state) ++
        AshStorage.Info.has_many_attachments(dsl_state)

    if attachments == [] or Ash.Resource.Info.multitenancy_strategy(dsl_state) do
      :ok
    else
      [
        {"blob resource", AshStorage.Info.storage_blob_resource!(dsl_state)},
        {"attachment resource", AshStorage.Info.storage_attachment_resource!(dsl_state)}
      ]
      |> Enum.filter(fn {_role, resource} -> requires_tenant?(resource) end)
      |> case do
        [] -> :ok
        scoped -> {:error, error(dsl_state, scoped)}
      end
    end
  end

  defp requires_tenant?(resource) do
    Code.ensure_loaded?(resource) and Ash.Resource.Info.resource?(resource) and
      not is_nil(Ash.Resource.Info.multitenancy_strategy(resource)) and
      not Ash.Resource.Info.multitenancy_global?(resource)
  end

  defp error(dsl_state, scoped) do
    module = Spark.Dsl.Verifier.get_persisted(dsl_state, :module)

    resources =
      Enum.map_join(scoped, "\n", fn {role, resource} ->
        "  * the #{role} #{inspect(resource)}, with the " <>
          "#{inspect(Ash.Resource.Info.multitenancy_strategy(resource))} strategy"
      end)

    Spark.Error.DslError.exception(
      module: module,
      path: [:storage],
      message: """
      #{inspect(module)} has no multitenancy, but its storage resources require a tenant:

      #{resources}

      Calls that use rows of these resources must pass a tenant, and fail
      without one: attaching, detaching and purging files, loading files and
      their URLs, and destroying a record when that reads its attachments or
      purges its files. Background jobs get the tenant from the call that
      enqueued them.

      Give #{inspect(module)} a multitenancy strategy, or make the storage
      resources usable without a tenant with `global? true` in their
      `multitenancy` section.
      """
    )
  end
end
