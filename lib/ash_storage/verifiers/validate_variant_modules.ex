defmodule AshStorage.Verifiers.ValidateVariantModules do
  @moduledoc false
  # A declared variant module must define `transform/3` or `transform/4`,
  # or every generation of the variant fails. Checked here, once the host
  # has compiled: loading the module while the host compiles would make it a
  # compile-time dependency of the host. Spark prints the error as a
  # warning.
  use Spark.Dsl.Verifier

  def verify(dsl_state) do
    module = Spark.Dsl.Verifier.get_persisted(dsl_state, :module)

    dsl_state
    |> AshStorage.Info.attachments()
    |> Enum.flat_map(fn attachment ->
      for variant <- attachment.variants || [], do: {attachment, variant}
    end)
    |> Enum.find_value(:ok, fn {attachment, variant} ->
      {variant_module, _opts} = AshStorage.VariantDefinition.normalize(variant)

      if Code.ensure_loaded?(variant_module) and
           not function_exported?(variant_module, :transform, 3) and
           not function_exported?(variant_module, :transform, 4) do
        {:error, error(module, attachment, variant, variant_module)}
      end
    end)
  end

  defp error(module, attachment, variant, variant_module) do
    type = if attachment.type == :one, do: :has_one_attached, else: :has_many_attached

    Spark.Error.DslError.exception(
      module: module,
      path: [:storage, type, attachment.name, :variant, variant.name],
      message: """
      The variant #{inspect(variant.name)} of #{inspect(attachment.name)} on \
      #{inspect(module)} uses #{inspect(variant_module)}, which defines neither \
      transform/3 nor transform/4, so its generation fails.

      Define one of them in #{inspect(variant_module)}; see `AshStorage.Variant`.
      """
    )
  end
end
