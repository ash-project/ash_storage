defmodule AshStorage.BlobResource.Info do
  @moduledoc false
  # What a blob resource knows about the rest of the application.

  @doc """
  The attachment resources whose rows reference blobs of `blob_resource`,
  found through the marker module each attachment resource defines.
  """
  @spec attachment_resources(Ash.Resource.t()) :: [Ash.Resource.t()]
  def attachment_resources(blob_resource),
    do: AshStorage.Registry.attachment_resources(blob_resource)
end
