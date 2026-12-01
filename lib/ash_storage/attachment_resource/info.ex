defmodule AshStorage.AttachmentResource.Info do
  @moduledoc false
  # The `host` and `belongs_to_resource` entries of an attachment resource. The
  # entries are told apart by their struct's module here only, so that callers
  # do not match on the structs and gain a dependency on the extension.

  alias AshStorage.AttachmentResource.{BelongsToResource, Host}

  @doc "The `host` entries of `attachment_resource`, a module or its DSL state."
  def hosts(attachment_resource), do: entities(attachment_resource, Host)

  @doc "The `belongs_to_resource` entries of `attachment_resource`."
  def parents(attachment_resource), do: entities(attachment_resource, BelongsToResource)

  @doc "The `host` entry of `attachment_resource` that lists `resource`, or `nil`."
  def host(attachment_resource, resource) do
    Enum.find(hosts(attachment_resource), &(&1.resource == resource))
  end

  @doc "The `belongs_to_resource` entry of `attachment_resource` for `resource`, or `nil`."
  def parent(attachment_resource, resource) do
    Enum.find(parents(attachment_resource), &(&1.resource == resource))
  end

  defp entities(attachment_resource, struct) do
    attachment_resource
    |> Spark.Dsl.Extension.get_entities([:attachment])
    |> Enum.filter(&is_struct(&1, struct))
  end
end
