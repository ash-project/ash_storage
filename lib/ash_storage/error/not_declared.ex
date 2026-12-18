defmodule AshStorage.Error.NotDeclared do
  @moduledoc """
  A name that the resource does not declare.

  A caller sees it when it names an attachment, a variant or an analyzer
  that the resource's `storage` section does not declare: from the
  functions of `AshStorage.Operations` that take such a name, and from
  `AshStorage.Changes.Builtins.attach_file/2` and `attach_blob/2` in an
  action, where it is reported inside `Ash.Error.Invalid`.

  - `:resource` - the resource the name was looked up on: the host for an
    attachment or a variant, the blob resource for an analyzer
  - `:kind` - `:attachment`, `:variant` or `:analyzer`
  - `:name` - the name as it was given

  For an analyzer, the name is looked up in the blob's row: a blob that no
  attach gave an entry for the analyzer has none, whatever the resource
  declares now.
  """
  use Splode.Error, fields: [:resource, :kind, :name], class: :invalid

  @type t :: %__MODULE__{
          resource: module() | nil,
          kind: :attachment | :variant | :analyzer,
          name: atom() | String.t() | nil
        }

  @impl true
  def message(error) do
    "#{kind(error.kind)} #{inspect(error.name)} is not declared" <>
      if(error.resource, do: " on #{inspect(error.resource)}", else: "")
  end

  defp kind(:attachment), do: "the attachment"
  defp kind(:variant), do: "the variant"
  defp kind(:analyzer), do: "the analyzer"
  defp kind(_kind), do: "the name"
end
