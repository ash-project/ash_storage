defmodule AshStorage.Error.Denied do
  @moduledoc """
  The service refused the request's credentials or signature, or the file
  may not be accessed.

  `:reason` is the status or code the service answered, or a POSIX error
  such as `:eacces`.
  """
  use Splode.Error, fields: [:service, :operation, :key, :reason], class: :forbidden

  @type t :: %__MODULE__{
          service: atom() | nil,
          operation: atom() | nil,
          key: String.t() | nil,
          reason: term()
        }

  @impl true
  def message(error) do
    "access denied by the storage service" <>
      AshStorage.Error.reason_text(error.reason) <> AshStorage.Error.origin(error)
  end
end
