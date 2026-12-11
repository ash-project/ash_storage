defmodule AshStorage.Verifiers.ValidateService do
  @moduledoc false
  # The service a host or an attachment names must be one its blob resource
  # declares, or every upload through it would fail.
  use Spark.Dsl.Verifier

  def verify(dsl_state) do
    module = Spark.Dsl.Verifier.get_persisted(dsl_state, :module)
    blob_resource = Spark.Dsl.Extension.get_opt(dsl_state, [:storage], :blob_resource)

    if blob_resource && Code.ensure_loaded?(blob_resource) &&
         Spark.Dsl.is?(blob_resource, Ash.Resource) do
      declared = AshStorage.Services.names(blob_resource)

      dsl_state
      |> named_services()
      |> Enum.reject(fn {_path, name} -> name in declared end)
      |> case do
        [] -> :ok
        [{path, name} | _] -> {:error, error(module, blob_resource, path, name, declared)}
      end
    else
      :ok
    end
  end

  # Each name given, with where it is given
  defp named_services(dsl_state) do
    resource =
      case Spark.Dsl.Extension.get_opt(dsl_state, [:storage], :service) do
        nil -> []
        name -> [{[:storage, :service], name}]
      end

    attachments =
      for %{service: name} = attachment <- AshStorage.Info.attachments(dsl_state),
          not is_nil(name) do
        type = if attachment.type == :one, do: :has_one_attached, else: :has_many_attached
        {[:storage, type, attachment.name, :service], name}
      end

    resource ++ attachments
  end

  defp error(module, blob_resource, path, name, declared) do
    names =
      case declared do
        [] -> "none"
        names -> Enum.map_join(names, ", ", &inspect/1)
      end

    Spark.Error.DslError.exception(
      module: module,
      path: path,
      message: """
      #{inspect(module)} names the service #{inspect(name)}, which its blob resource \
      #{inspect(blob_resource)} does not declare. It declares: #{names}.

      Declare the service in the blob resource's `services` section:

          services do
            service #{inspect(name)}, {module, options}
          end
      """
    )
  end
end
