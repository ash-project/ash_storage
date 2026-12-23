defmodule AshStorage.Calculations.VariantUrl do
  @moduledoc false
  # `<name>_<variant>_url` of a `has_one_attached`; see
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
      records
      # no attachment, or an attachment or a blob the reader may not read
      |> Enum.map(fn record ->
        case Map.get(record, attachment_name) do
          %{blob: %{} = blob} -> blob
          _ -> nil
        end
      end)
      |> Variants.urls!(variant_def, target, context)
    end)
  end
end
