defmodule AshStorage.Error.ChecksumMismatch do
  @moduledoc """
  The bytes are not the ones announced.

  Returned when a service refuses an upload whose bytes do not match the
  checksum sent with them, and when bytes read back do not match the
  checksum the blob records.

  - `:algorithm` - `:md5` or `:sha256`
  - `:expected` - the base64 digest the bytes should have had, when known
  - `:actual` - the base64 digest they had, when known
  """
  use Splode.Error,
    fields: [:service, :operation, :key, :algorithm, :expected, :actual],
    class: :invalid

  @type t :: %__MODULE__{
          service: atom() | nil,
          operation: atom() | nil,
          key: String.t() | nil,
          algorithm: :md5 | :sha256 | nil,
          expected: String.t() | nil,
          actual: String.t() | nil
        }

  @impl true
  def message(error) do
    algorithm = if error.algorithm, do: " #{error.algorithm}", else: ""
    "the#{algorithm} checksum of the file does not match" <> AshStorage.Error.origin(error)
  end
end
