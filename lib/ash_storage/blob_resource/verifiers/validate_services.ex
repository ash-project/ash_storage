defmodule AshStorage.BlobResource.Verifiers.ValidateServices do
  @moduledoc false
  # A service declared without a definition is defined in the application's
  # configuration under the blob resource's `otp_app`, so a blob resource
  # without one could never resolve it. A definition that takes options from
  # the tenant needs a blob resource with multitenancy: rows without a
  # tenant could not reach their files again.
  use Spark.Dsl.Verifier

  def verify(dsl_state) do
    with :ok <- verify_defined(dsl_state) do
      verify_tenant_opts(dsl_state)
    end
  end

  defp verify_tenant_opts(dsl_state) do
    module = Spark.Dsl.Verifier.get_persisted(dsl_state, :module)

    from_tenant =
      for %{definition: {_module, opts}, name: name} <-
            AshStorage.BlobResource.Info.services(dsl_state),
          Keyword.has_key?(opts, :tenant_opts),
          do: name

    if from_tenant == [] or Ash.Resource.Info.multitenancy_strategy(dsl_state) do
      :ok
    else
      {:error,
       Spark.Error.DslError.exception(
         module: module,
         path: [:services],
         message: """
         #{inspect(module)} has no multitenancy, and #{Enum.map_join(from_tenant, ", ", &inspect/1)} \
         #{if match?([_], from_tenant), do: "takes its", else: "take their"} options from the \
         tenant with `:tenant_opts`. Its rows carry no tenant, so a purge that starts from a row \
         could not reach the file again.

         Give the blob resource multitenancy, or take `:tenant_opts` out of the definition.
         """
       )}
    end
  end

  defp verify_defined(dsl_state) do
    module = Spark.Dsl.Verifier.get_persisted(dsl_state, :module)
    otp_app = Spark.Dsl.Verifier.get_persisted(dsl_state, :otp_app)

    undefined =
      dsl_state
      |> AshStorage.BlobResource.Info.services()
      |> Enum.filter(&is_nil(&1.definition))
      |> Enum.map(& &1.name)

    if undefined == [] or otp_app do
      :ok
    else
      {:error,
       Spark.Error.DslError.exception(
         module: module,
         path: [:services],
         message: """
         #{inspect(module)} declares #{Enum.map_join(undefined, ", ", &inspect/1)} without a \
         definition, and has no `otp_app` whose configuration could define \
         #{if match?([_], undefined), do: "it", else: "them"}.

         Give each a definition, `service :name, {module, options}`, or set `otp_app` on the \
         resource, `use Ash.Resource, otp_app: :my_app`, and define the services in the \
         configuration:

             config :my_app, #{inspect(module)},
               services: [#{hd(undefined)}: {module, options}]
         """
       )}
    end
  end
end
