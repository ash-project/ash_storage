defmodule AshStorage.Error.NotFound do
  @moduledoc """
  There is no file under the key.

  A service returns it from a read for a key that holds nothing, and from a
  read of something that is not a file, such as a directory. `delete/2`
  does not return it: deleting a key with no file is `:ok`.
  """
  use Splode.Error, fields: [:service, :operation, :key], class: :invalid

  @type t :: %__MODULE__{
          service: atom() | nil,
          operation: atom() | nil,
          key: String.t() | nil
        }

  @impl true
  def message(error) do
    "no file found" <> AshStorage.Error.origin(error)
  end
end
