defmodule AshStorage.Calculations.Url do
  @moduledoc false
  use Ash.Resource.Calculation

  @impl true
  def strict_loads?, do: false

  # sobelow_skip ["DOS.BinToAtom"]
  @impl true
  def load(_query, opts, _context) do
    case opts[:parent_resources] do
      [] ->
        [:name, :record_type, :blob]

      parents ->
        parent_fields = Enum.map(parents, fn {name, _} -> :"#{name}_id" end)
        [:name, :blob | parent_fields]
    end
  end

  @impl true
  def calculate(records, opts, context) do
    parent_resources = opts[:parent_resources]
    hosts = opts[:hosts] || %{}

    {:ok,
     Enum.map(records, fn attachment ->
       # a blob the reader may not read gives `nil`
       with %{blob: %{}} <- attachment,
            {:ok, resource} <- resolve_parent_resource(attachment, parent_resources, hosts),
            {:ok, attachment_def} <- attachment_def(resource, attachment.name),
            {:ok, {service_mod, service_opts}} <-
              AshStorage.Info.service_for_attachment(resource, attachment_def) do
         ctx =
           AshStorage.Service.Context.new(service_opts,
             resource: resource,
             attachment: attachment_def,
             actor: Map.get(context, :actor),
             tenant: Map.get(context, :tenant)
           )

         blob = attachment.blob

         url_ctx =
           AshStorage.Service.Context.put_blob_metadata(ctx,
             content_type: blob.content_type,
             filename: blob.filename
           )

         service_mod.url(blob.key, url_ctx)
       else
         _ -> nil
       end
     end)}
  end

  # The host's attachment of that name, found without making an atom of a
  # stored value
  defp attachment_def(resource, name) do
    case Enum.find(AshStorage.Info.attachments(resource), &(to_string(&1.name) == name)) do
      nil -> :error
      attachment_def -> {:ok, attachment_def}
    end
  end

  # A polymorphic attachment resource names the host by its listed record
  # type; a record type no host has gives no URL
  defp resolve_parent_resource(attachment, [], hosts) do
    Map.fetch(hosts, attachment.record_type)
  end

  # sobelow_skip ["DOS.BinToAtom"]
  defp resolve_parent_resource(attachment, parent_resources, _hosts) do
    case Enum.find_value(parent_resources, fn {name, resource} ->
           if Map.get(attachment, :"#{name}_id") != nil, do: resource
         end) do
      nil -> :error
      resource -> {:ok, resource}
    end
  end
end
