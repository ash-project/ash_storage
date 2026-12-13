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
    tenant = fn -> scope.tenant || Services.blob_tenant(blob_resource, blob) end

    with {:ok, {module, opts}} <- definition(blob_resource, blob.service_name, tenant) do
      name = declared_name(blob_resource, blob.service_name)
      {:ok, {module, context(opts, name, blob_resource, blob, scope, target)}}
    end
  end

  @doc """
  What `module` grants as `ctx` configures it. A name outside the closed set
  raises `ArgumentError` naming the module.
  """
  @spec capabilities(module(), Context.t()) :: [AshStorage.Service.capability()]
  def capabilities(module, %Context{} = ctx) do
    granted = module.capabilities(ctx)
    known = AshStorage.Service.known_capabilities()

    case granted do
      list when is_list(list) ->
        case Enum.reject(list, &(&1 in known)) do
          [] -> list
          unknown -> raise ArgumentError, unknown_message(module, unknown, known)
        end

      other ->
        raise ArgumentError,
              "#{inspect(module)}.capabilities/1 returned #{inspect(other)}, not a list of " <>
                "capabilities"
    end
  end

  defp unknown_message(module, unknown, known) do
    "#{inspect(module)}.capabilities/1 grants #{Enum.map_join(unknown, ", ", &inspect/1)}, " <>
      "which is not a capability; the capabilities are #{Enum.map_join(known, ", ", &inspect/1)}"
  end

  @doc "Whether `module` grants `capability` as `ctx` configures it."
  @spec granted?(module(), Context.t(), AshStorage.Service.capability()) :: boolean()
  def granted?(module, %Context{} = ctx, capability),
    do: capability in capabilities(module, ctx)

  @doc """
  `:ok` when `module` grants `capability` as `ctx` configures it, else
  `AshStorage.Error.Unsupported` for `operation`.
  """
  @spec check_grant(module(), Context.t(), AshStorage.Service.capability(), atom()) ::
          :ok | {:error, AshStorage.Error.Unsupported.t()}
  def check_grant(module, %Context{} = ctx, capability, operation) do
    if granted?(module, ctx, capability) do
      :ok
    else
      {:error,
       %AshStorage.Error.Unsupported{
         service: ctx.service,
         operation: operation,
         capability: capability
       }}
    end
  end

  @doc """
  Calls `module.upload/3` and returns the state it kept for the blob, or
  `nil`. A result other than `{:ok, map}` with no key but `:state`, whose
  state is a map, or `{:error, error}`, fails the upload with
  `{:error, %ArgumentError{}}` naming the module: a service cannot set the
  blob's attributes. The file may be stored by then, so the caller cleans
  up as after any failed upload.
  """
  @spec upload(module(), String.t(), AshStorage.Service.Source.t(), Context.t()) ::
          {:ok, map() | nil} | {:error, term()}
  def upload(module, key, %AshStorage.Service.Source{} = source, %Context{} = ctx) do
    case module.upload(key, source, ctx) do
      {:ok, result} when is_map(result) and not is_struct(result) ->
        case Map.keys(result) -- [:state] do
          [] -> state(module, Map.get(result, :state))
          keys -> {:error, ArgumentError.exception(result_message(module, keys))}
        end

      {:error, _} = error ->
        error

      other ->
        {:error,
         ArgumentError.exception(
           "#{inspect(module)}.upload/3 returned #{inspect(other)}; it returns " <>
             "{:ok, %{}}, {:ok, %{state: map}} or {:error, error}"
         )}
    end
  end

  defp state(_module, nil), do: {:ok, nil}
  defp state(_module, state) when is_map(state) and not is_struct(state), do: {:ok, state}

  defp state(module, other) do
    {:error,
     ArgumentError.exception(
       "#{inspect(module)}.upload/3 returned a :state that is not a map: #{inspect(other)}"
     )}
  end

  defp result_message(module, keys) do
    "#{inspect(module)}.upload/3 returned #{keys |> Enum.sort() |> Enum.map_join(", ", &inspect/1)}; " <>
      "the result of upload/3 takes :state alone, and a service cannot set the blob's " <>
      "attributes"
  end

  @doc "The text a blob's row holds for the service `name`."
  @spec stored_name(Services.name()) :: String.t()
  def stored_name(name) when is_atom(name), do: Atom.to_string(name)

  # The definition of a name, for the tenant `tenant_fun` gives when the
  # definition takes options from it
  defp definition(blob_resource, name, tenant_fun),
    do: Services.resolve(blob_resource, name, tenant_fun)

  # The declared atom of a name that `Services.fetch/3` has found
  defp declared_name(_blob_resource, name) when is_atom(name), do: name

  defp declared_name(blob_resource, name) when is_binary(name),
    do: blob_resource |> Services.names() |> Enum.find(&(Atom.to_string(&1) == name))

  defp context(service_opts, name, blob_resource, blob, scope, target) do
    Context.new(service_opts,
      service: name,
      blob_resource: blob_resource,
      blob: blob,
      state: blob && AshStorage.Pipeline.State.service(blob),
      resource: target && target.resource,
      attachment: target && target.attachment,
      actor: scope.actor,
      tenant: scope.tenant
    )
  end
end
