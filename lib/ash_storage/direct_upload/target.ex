defmodule AshStorage.DirectUpload.Target do
  @moduledoc """
  Where and how a client uploads a file, as a service's
  `c:AshStorage.Service.direct_upload/3` returns it.

  - `:url` - where to upload the file
  - `:method` - `:put` to send the file as the body, or `:post` to send a
    `multipart/form-data` form with `:fields` and the file last
  - `:headers` - headers to send with the upload, as a map of strings
  - `:fields` - the form fields of a `:post` upload, as a map of strings
  - `:expires_at` - when the service stops accepting the upload, or `nil`
    when it does not say
  - `:checksum_algorithm` - the algorithm of the declared checksum when the
    upload will be verified against it, by the service as it receives the
    bytes or by the library when the upload is attached; `nil` when it will
    not be. `AshStorage.Operations.prepare_direct_upload/3` refuses a
    declared checksum with an `Ash.Error.Changes.InvalidArgument` on
    `:checksum` unless the
    target names its algorithm here, so a service returns it only for a
    checksum that will be verified.

  `AshStorage.Operations.prepare_direct_upload/3` copies `:url`,
  `:method`, `:headers`, `:fields` and `:expires_at` into the
  `AshStorage.DirectUpload` it returns.
  """

  @enforce_keys [:url, :method]
  defstruct [:url, :method, :expires_at, :checksum_algorithm, headers: %{}, fields: %{}]

  @type t :: %__MODULE__{
          url: String.t(),
          method: :put | :post,
          headers: %{String.t() => String.t()},
          fields: %{String.t() => String.t()},
          expires_at: DateTime.t() | nil,
          checksum_algorithm: :md5 | :sha256 | nil
        }
end
