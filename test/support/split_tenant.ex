defmodule AshStorage.Test.SplitTenant do
  @moduledoc false
  # A tenant that host resources and storage resources convert differently,
  # so a blob's tenant differs from its host record's
  defstruct [:id]

  defimpl Ash.ToTenant do
    def to_tenant(%{id: id}, resource) do
      if AshStorage in Spark.extensions(resource), do: id, else: "storage-" <> id
    end
  end
end
