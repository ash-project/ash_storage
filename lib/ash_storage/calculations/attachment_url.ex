defmodule AshStorage.Calculations.AttachmentUrl do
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
    {:ok, attachment_def} = AshStorage.Info.attachment(resource, attachment_name)

    {:ok, {service_mod, service_opts}} =
      AshStorage.Info.service_for_attachment(resource, attachment_def)

    ctx =
      AshStorage.Service.Context.new(service_opts,
        resource: resource,
        attachment: attachment_def,
        actor: Map.get(context, :actor),
        tenant: Map.get(context, :tenant)
      )

    {:ok,
     Enum.map(records, fn record ->
       case Map.get(record, attachment_name) do
         # an attachment or a blob the reader may not read
         %{blob: nil} ->
           nil

         nil ->
           nil

         attachment ->
           blob = attachment.blob

           url_ctx =
             AshStorage.Service.Context.put_blob_metadata(ctx,
               content_type: blob.content_type,
               filename: blob.filename
             )

           service_mod.url(blob.key, url_ctx)
       end
     end)}
  end
end
