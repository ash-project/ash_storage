defmodule AshStorage.Calculations.VariantUrls do
  @moduledoc false
  # `<name>_<variant>_urls` of a `has_many_attached`; see
  # `AshStorage.Calculations.Variants`
  use Ash.Resource.Calculation

  alias AshStorage.Calculations.{BlobUrl, Variants}

  @impl true
  def strict_loads?, do: false

  @impl true
  def load(_query, opts, _context) do
    [{opts[:attachment_name], :blob}]
  end

  @impl true
  def calculate(records, opts, context) do
    attachment_name = opts[:attachment_name]
    {:ok, target} = AshStorage.Pipeline.resolve(opts[:resource], attachment_name)
    variant_def = Enum.find(target.attachment.variants, &(&1.name == opts[:variant_name]))

    BlobUrl.values(fn ->
      # each record's sources, a blob the reader may not read as `nil`
      sources =
        Enum.map(records, fn record ->
          case Map.get(record, attachment_name) do
            attachments when is_list(attachments) -> Enum.map(attachments, & &1.blob)
            _ -> []
          end
        end)

      urls = sources |> List.flatten() |> Variants.urls!(variant_def, target, context)

      # back into each record's list
      {lists, []} =
        Enum.map_reduce(sources, urls, fn record_sources, urls ->
          Enum.split(urls, length(record_sources))
        end)

      lists
    end)
  end
end
