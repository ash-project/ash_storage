defmodule AshStorage.Error.Invalid do
  @moduledoc """
  The request cannot succeed as it was made.

  A key the service does not accept, an option that is missing or wrong, or
  credentials that cannot be found. Repeating the request does not help.
  `:reason` names the problem: a status or code the service answered, or an
  atom such as `:missing_credentials` or `:invalid_key`.
  """
  use Splode.Error, fields: [:service, :operation, :key, :reason], class: :invalid

  @type t :: %__MODULE__{
          service: atom() | nil,
          operation: atom() | nil,
          key: String.t() | nil,
          reason: term()
        }

  @impl true
  def message(error) do
    "invalid storage request" <>
      AshStorage.Error.reason_text(error.reason) <> AshStorage.Error.origin(error)
  end
end
