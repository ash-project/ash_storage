defmodule AshStorage.Calculations.AttachmentUrls do
  @moduledoc false
  use Ash.Resource.Calculation

  alias AshStorage.Calculations.BlobUrl

  @impl true
  def strict_loads?, do: false

  @impl true
  def load(_query, opts, _context) do
    [{opts[:attachment_name], :blob}]
  end

  @impl true
  def calculate(records, opts, context) do
    attachment_name = opts[:attachment_name]
    resource = opts[:resource]
    {:ok, target} = AshStorage.Pipeline.resolve(resource, attachment_name)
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

              att ->
                BlobUrl.attachment_url!(att.blob, scope, target)
            end)

          _other ->
            []
        end
      end)
    end)
  end
end
