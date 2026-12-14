defmodule AshStorage.DirectUpload.Request do
  @moduledoc """
  What a client declared for a direct upload, as a service's
  `c:AshStorage.Service.direct_upload/3` receives it.

  - `:content_type` - the declared content type; `"application/octet-stream"`
    when the client declared none
  - `:filename` - the declared filename
  - `:byte_size` - the declared size in bytes; the upload must be exactly
    this size
  - `:checksum` - the declared checksum as `{algorithm, base64}`, or `nil`
    when none was declared
  - `:expires_in` - how long the target should accept the upload, in
    seconds
  - `:max_size` - the attachment's size limit in bytes, or `nil` for none;
    the declared size is within it

  `AshStorage.Operations.prepare_direct_upload/3` sets every field but
  `:checksum`, which is `nil` when nothing was declared, and has checked
  the declared size and type against the attachment's rules before the
  service is asked. A service decides what of the request its target holds
  the client to, and says in the target's `:checksum_algorithm` whether the
  declared checksum will be verified.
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
