defmodule AshStorage.Pipeline.Target do
  @moduledoc false
  # A resolved attachment: the host resource, its attachment definition, the
  # name of the service it uses and the resources that reference it. Built by
  # `AshStorage.Pipeline.resolve/2`. `AshStorage.Pipeline.Service` resolves the
  # service.

  defstruct [:resource, :attachment, :service, :blob_resource, :attachment_resource, :owner]

  @type t :: %__MODULE__{
          resource: Ash.Resource.t(),
          attachment: AshStorage.AttachmentDefinition.t(),
          service: AshStorage.Services.name() | nil,
          blob_resource: Ash.Resource.t(),
          attachment_resource: Ash.Resource.t(),
          owner: AshStorage.Pipeline.Owner.t()
        }

  @doc "The service options persisted on `blob`, cast back to a keyword list."
  @spec persisted_service_opts(struct()) :: keyword()
  def persisted_service_opts(blob) do
    service_mod = blob.service_name

    if Code.ensure_loaded?(service_mod) and
         function_exported?(service_mod, :service_opts_fields, 0) do
      fields = service_mod.service_opts_fields()

      case Ash.Type.cast_stored(Ash.Type.Keyword, blob.service_opts || %{}, fields: fields) do
        {:ok, opts} -> opts
        _ -> []
      end
    else
      []
    end
  end

  @doc "The part of `service_opts` that is stored on a new blob."
  @spec persistable_service_opts(module(), keyword()) :: map()
  def persistable_service_opts(service_mod, service_opts) do
    if Code.ensure_loaded?(service_mod) and
         function_exported?(service_mod, :service_opts_fields, 0) do
      field_names = Keyword.keys(service_mod.service_opts_fields())

      service_opts
      |> Keyword.take(field_names)
      |> Map.new()
    else
      %{}
    end
  end
end
