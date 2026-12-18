defmodule AshStorage.Error.UnknownService do
  @moduledoc """
  A service name that the blob resource cannot resolve.

  - `:blob_resource` - the blob resource the name was looked up on
  - `:name` - the name, an atom, or the text stored on a blob's row
  - `:reason` - `:not_declared` when the blob resource's `services` section
    does not list the name, `:not_defined` when it lists the name but
    neither the section nor the application's configuration defines it,
    `:not_configured` when an attachment names no service at all, neither
    itself nor through its resource's `storage` section; `:name` is then
    `nil`

  A blob whose row names a service that is not declared cannot be read,
  served or deleted until the name is declared again. See
  `AshStorage.Services`.
  """
  use Splode.Error, fields: [:blob_resource, :name, :reason], class: :framework

  @type t :: %__MODULE__{
          blob_resource: module() | nil,
          name: atom() | String.t() | nil,
          reason: :not_declared | :not_defined | :not_configured | nil
        }

  @impl true
  def message(%{reason: :not_configured} = error) do
    "no storage service is configured" <>
      if(error.blob_resource, do: " for #{inspect(error.blob_resource)}", else: "")
  end

  def message(error) do
    "the storage service #{inspect(error.name)} " <>
      case error.reason do
        :not_defined -> "is declared but not defined"
        _ -> "is not declared"
      end <>
      if(error.blob_resource, do: " on #{inspect(error.blob_resource)}", else: "")
  end
end
