defmodule AshStorage.DirectUpload do
  @moduledoc """
  A prepared direct upload, as `AshStorage.Operations.prepare_direct_upload/3`
  returns it: where the client uploads the file, and the signed blob id it
  sends to the action that attaches it.

  - `:signed_blob_id` - the id for `AshStorage.Changes.Builtins.attach_blob/2`,
    signed for the resource and the attachment the upload was prepared for;
    see [Direct uploads](direct-uploads.md#signed-blob-ids)
  - `:signed_blob_id_expires_at` - when that id expires
  - `:url` - where to upload the file
  - `:method` - `:put` to send the file as the body, or `:post` to send a
    `multipart/form-data` form with `:fields` and the file last
  - `:headers` - headers to send with the upload, as a map
  - `:fields` - the form fields of a `:post` upload, as a map; empty otherwise
  - `:expires_at` - when the upload target stops accepting the upload, or
    `nil` when the service does not report it

  The two expiries are apart: the upload has to reach the service before
  `:expires_at`, and the attach has to happen before
  `:signed_blob_id_expires_at`.

  The blob is not in it. Server code that needs the blob row can verify the
  id with `AshStorage.Token.verify/3` and the blob resource's
  `signing_secret`, and read the blob whose key is in its `b` claim.

  Everything in it is meant for the client, and it encodes to JSON as it is:

      Jason.encode!(upload)
  """

  @derive Jason.Encoder
  @enforce_keys [:signed_blob_id, :signed_blob_id_expires_at, :url, :method]
  defstruct [
    :signed_blob_id,
    :signed_blob_id_expires_at,
    :url,
    :method,
    headers: %{},
    fields: %{},
    expires_at: nil
  ]

  @type t :: %__MODULE__{
          signed_blob_id: String.t(),
          signed_blob_id_expires_at: DateTime.t(),
          url: String.t(),
          method: :put | :post,
          headers: %{optional(String.t()) => String.t()},
          fields: %{optional(String.t()) => String.t()},
          expires_at: DateTime.t() | nil
        }

  @doc false
  # Builds the struct from the map a service's `direct_upload/2` returned
  @spec new(map(), String.t(), DateTime.t()) :: t()
  def new(upload_info, signed_blob_id, signed_blob_id_expires_at) do
    %__MODULE__{
      signed_blob_id: signed_blob_id,
      signed_blob_id_expires_at: signed_blob_id_expires_at,
      url: Map.fetch!(upload_info, :url),
      method: Map.get(upload_info, :method) || :put,
      headers: to_map(Map.get(upload_info, :headers)),
      fields: to_map(Map.get(upload_info, :fields)),
      expires_at: Map.get(upload_info, :expires_at)
    }
  end

  defp to_map(nil), do: %{}
  defp to_map(pairs), do: Map.new(pairs)
end
