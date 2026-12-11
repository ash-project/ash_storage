defmodule AshStorage.Error.Unavailable do
  @moduledoc """
  The service could not be reached, or failed while handling the request.

  The same request may succeed later. `:reason` is the status the service
  answered, the reason of a transport error such as `:econnrefused`, or a
  POSIX error such as `:enospc`.
  """
  use Splode.Error, fields: [:service, :operation, :key, :reason], class: :unknown

  @type t :: %__MODULE__{
          service: atom() | nil,
          operation: atom() | nil,
          key: String.t() | nil,
          reason: term()
        }

  @impl true
  def message(error) do
    "the storage service is unavailable" <>
      AshStorage.Error.reason_text(error.reason) <> AshStorage.Error.origin(error)
  end
end
