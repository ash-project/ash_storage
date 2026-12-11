defmodule AshStorage.Calculations.AttachmentUrls do
  @moduledoc false
  use Ash.Resource.Calculation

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
    {:ok, {service_mod, ctx}} = AshStorage.Pipeline.Service.for_target(target, scope)

    {:ok,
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
               blob = att.blob

               url_ctx =
                 AshStorage.Service.Context.put_blob_metadata(ctx,
                   content_type: blob.content_type,
                   filename: blob.filename
                 )

               service_mod.url(blob.key, url_ctx)
           end)

         _other ->
           []
       end
     end)}
  end
end
