defmodule AshStorage.Pipeline.BlobKey do
  @moduledoc false
  # The blob resource's primary key, which has one attribute of any name.
  # Everything that refers to a blob (an attachment's `blob_id`, a variant's
  # `variant_of_blob_id`, the `blob_id` argument) holds its value, so the
  # library reads a blob's key through here and never as `blob.id`.

  @doc "The name of the blob resource's primary key attribute."
  @spec name(module()) :: atom()
  def name(blob_resource) do
    [key] = Ash.Resource.Info.primary_key(blob_resource)
    key
  end

  @doc "The value of a blob's primary key."
  @spec value(struct()) :: term()
  def value(%blob_resource{} = blob), do: Map.fetch!(blob, name(blob_resource))
end
