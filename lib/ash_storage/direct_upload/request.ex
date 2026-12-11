defmodule AshStorage.DirectUpload.Request do
  @moduledoc """
  What a client declared for a direct upload, as a service's
  `c:AshStorage.Service.direct_upload/3` receives it.

  - `:content_type` - the declared content type, or `nil`
  - `:filename` - the declared filename
  - `:byte_size` - the declared size in bytes, or `nil`
  - `:checksum` - the declared checksum as `{algorithm, base64}`, or `nil`
  - `:expires_in` - how long the target should accept the upload, in
    seconds; `nil` for the service's default
  - `:max_size` - the largest upload the target should accept, in bytes;
    `nil` for no limit

  A `nil` means not declared. `AshStorage.Operations.prepare_direct_upload/3`
  leaves `:expires_in` and `:max_size` `nil` for now.

  The bundled services build their targets from their options, as before,
  and report in the target's `:checksum_algorithm` whether they verify the
  declared checksum.
  """

  defstruct [:content_type, :filename, :byte_size, :checksum, :expires_in, :max_size]

  @type t :: %__MODULE__{
          content_type: String.t() | nil,
          filename: String.t() | nil,
          byte_size: non_neg_integer() | nil,
          checksum: {:md5 | :sha256, String.t()} | nil,
          expires_in: pos_integer() | nil,
          max_size: pos_integer() | nil
        }
end
