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
end
