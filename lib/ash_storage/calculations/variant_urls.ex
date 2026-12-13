defmodule AshStorage.Calculations.VariantUrls do
  @moduledoc false
  use Ash.Resource.Calculation

  alias AshStorage.Calculations.BlobUrl

  @impl true
  def strict_loads?, do: false

  @impl true
  def load(_query, opts, _context) do
    [{opts[:attachment_name], blob: :variants}]
  end

  @impl true
  def calculate(records, opts, context) do
    attachment_name = opts[:attachment_name]
    variant_name = opts[:variant_name]
    resource = opts[:resource]
    {:ok, target} = AshStorage.Pipeline.resolve(resource, attachment_name)
    variant_def = Enum.find(target.attachment.variants, &(&1.name == variant_name))
    scope = AshStorage.Pipeline.Scope.from_calculation(context)

    BlobUrl.values(fn ->
      Enum.map(records, fn record ->
        case Map.get(record, attachment_name) do
          nil ->
            []

          attachments when is_list(attachments) ->
            Enum.map(attachments, fn
              # a blob the reader may not read
              %{blob: nil} ->
                nil

              attachment ->
                source_blob = attachment.blob

                variant_blob =
                  find_variant_blob(source_blob, variant_def) ||
                    generate_variant(source_blob, variant_def, target, scope)

                if variant_blob, do: BlobUrl.url!(variant_blob, scope, target)
            end)

          _single ->
            []
        end
      end)
    end)
  end

  defp find_variant_blob(source_blob, variant_def) do
    digest = AshStorage.VariantDefinition.digest(variant_def)

    Enum.find(source_blob.variants, fn v ->
      v.variant_name == to_string(variant_def.name) && v.variant_digest == digest
    end)
  end

  defp generate_variant(source_blob, variant_def, target, scope) do
    # a read that loses the claim to another call, or finds the variant
    # failed, gets no URL; a source whose service cannot be resolved fails
    # the calculation
    case AshStorage.VariantGenerator.generate(source_blob, variant_def, target, scope, :read) do
      {:ok, variant_blob} -> variant_blob
      {:error, %AshStorage.Error.UnknownService{} = error} -> BlobUrl.fail!(error)
      {:error, _} -> nil
    end
  end
end
