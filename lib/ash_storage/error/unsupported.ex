defmodule AshStorage.Error.Unsupported do
  @moduledoc """
  The service cannot do what was asked.

  - `:capability` - what was asked for, such as `:direct_upload`
  - `:reason` - why not, when there is more to say
  """
  use Splode.Error,
    fields: [:service, :operation, :key, :capability, :reason],
    class: :framework

  @type t :: %__MODULE__{
          service: atom() | nil,
          operation: atom() | nil,
          key: String.t() | nil,
          capability: atom() | nil,
          reason: term()
        }

  @impl true
  def message(error) do
    capability = if error.capability, do: inspect(error.capability), else: "this request"

    "the storage service does not support #{capability}" <>
      AshStorage.Error.reason_text(error.reason) <> AshStorage.Error.origin(error)
  end
end
