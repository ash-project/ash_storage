defmodule AshStorage.Pipeline.Service do
  @moduledoc false
  # The service a call uses, and the context for it. `for_target/2` is for a
  # new upload under an attachment: the service the host names.
  # `for_blob/3` is for anything done to an existing blob: the service its
  # row names, whatever the host names now.

  alias AshStorage.Pipeline.{Scope, Target}
  alias AshStorage.Service.Context
  alias AshStorage.Services

  @doc """
  The service the target's attachment names, resolved on its blob resource,
  and a context for it. `{:error, :no_service_configured}` when the host
  names none.
  """
  @spec for_target(Target.t(), Scope.t()) :: {:ok, {module(), Context.t()}} | {:error, term()}
  def for_target(%Target{service: nil}, _scope), do: {:error, :no_service_configured}

  def for_target(%Target{blob_resource: blob_resource, service: name} = target, %Scope{} = scope) do
    with {:ok, {module, opts}} <- definition(blob_resource, name, fn -> scope.tenant end) do
      {:ok, {module, context(opts, name, blob_resource, nil, scope, target)}}
    end
  end

  @doc """
  The service whose name `blob`'s row holds, resolved on the blob's
  resource, and a context for it that carries the blob. `target`, when
  given, fills in the host and the attachment. A name the blob resource
  does not declare is `AshStorage.Error.UnknownService`; no atom is made
  from it.
  """
  @spec for_blob(struct(), Scope.t(), Target.t() | nil) ::
          {:ok, {module(), Context.t()}} | {:error, term()}
  def for_blob(%blob_resource{} = blob, %Scope{} = scope, target \\ nil) do
    tenant = fn -> scope.tenant || blob_tenant(blob_resource, blob) end

    with {:ok, {module, opts}} <- definition(blob_resource, blob.service_name, tenant) do
      name = declared_name(blob_resource, blob.service_name)
      {:ok, {module, context(opts, name, blob_resource, blob, scope, target)}}
    end
  end

  @doc "The text a blob's row holds for the service `name`."
  @spec stored_name(Services.name()) :: String.t()
  def stored_name(name) when is_atom(name), do: Atom.to_string(name)

  # The definition of a name, for the tenant `tenant_fun` gives when the
  # definition takes options from it. The `:mirrors` option of a definition
  # is expanded into a Mirror.
  defp definition(blob_resource, name, tenant_fun) do
    with {:ok, definition} <- Services.resolve(blob_resource, name, tenant_fun) do
      {:ok, AshStorage.Service.Mirror.expand_sugar(definition)}
    end
  end

  # The tenant of a blob a call gives none for: the one it was read or
  # created in, else under attribute multitenancy its tenant attribute
  defp blob_tenant(blob_resource, blob) do
    case blob.__metadata__ do
      %{tenant: tenant} when not is_nil(tenant) -> tenant
      _ -> attribute_tenant(blob_resource, blob)
    end
  end

  defp attribute_tenant(blob_resource, blob) do
    with :attribute <- Ash.Resource.Info.multitenancy_strategy(blob_resource),
         attribute when not is_nil(attribute) <-
           Ash.Resource.Info.multitenancy_attribute(blob_resource),
         value when not is_nil(value) <- Map.get(blob, attribute) do
      {module, function, args} =
        Ash.Resource.Info.multitenancy_tenant_from_attribute(blob_resource)

      apply(module, function, [value | args])
    else
      _ -> nil
    end
  end

  # The declared atom of a name that `Services.fetch/3` has found
  defp declared_name(_blob_resource, name) when is_atom(name), do: name

  defp declared_name(blob_resource, name) when is_binary(name),
    do: blob_resource |> Services.names() |> Enum.find(&(Atom.to_string(&1) == name))

  defp context(service_opts, name, blob_resource, blob, scope, target) do
    Context.new(service_opts,
      service: name,
      blob_resource: blob_resource,
      blob: blob,
      resource: target && target.resource,
      attachment: target && target.attachment,
      actor: scope.actor,
      tenant: scope.tenant
    )
  end
end
