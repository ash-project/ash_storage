defmodule AshStorage.Plug.KeyService do
  @moduledoc false
  # The service of a key-only plug, `AshStorage.Plug.Redirect` or
  # `AshStorage.Plug.DiskUpload`: a `{module, options}` tuple, or a name that
  # `:blob_resource` declares, resolved on each request so that a definition
  # from runtime configuration is seen. Such a plug has a key and nothing
  # else, so it refuses an entry whose options come from the tenant, and a
  # service that does not grant `:serve_by_key` and the plug's other needs.

  alias AshStorage.Service.Context

  @type mount :: %{
          service: atom() | {module(), keyword()},
          blob_resource: module() | nil
        }

  @spec init(module(), keyword()) :: mount()
  def init(plug, opts) do
    blob_resource = Keyword.get(opts, :blob_resource)

    case Keyword.fetch(opts, :service) do
      {:ok, name} when is_atom(name) and not is_nil(name) ->
        if is_nil(blob_resource) do
          raise ArgumentError,
                "#{inspect(plug)}: `service: #{inspect(name)}` names a service, so it needs " <>
                  "`blob_resource:` with the blob resource that declares it"
        end

        %{service: name, blob_resource: blob_resource}

      {:ok, {module, service_opts} = definition} when is_atom(module) and is_list(service_opts) ->
        refuse_tenant_opts!(plug, inspect(module), service_opts)
        %{service: definition, blob_resource: blob_resource}

      _ ->
        raise ArgumentError,
              "#{inspect(plug)}: `:service` is required, as a `{module, options}` tuple or " <>
                "as the name of a service with `blob_resource:`"
    end
  end

  @doc """
  The service module and its context for a request, after the checks that
  do not depend on the key. Raises `ArgumentError` for a mount that cannot
  serve: a name that cannot be resolved, an entry with `:tenant_opts`, or a
  service that does not grant one of `capabilities`.
  """
  @spec resolve!(module(), mount(), [AshStorage.Service.capability()]) :: {module(), Context.t()}
  def resolve!(plug, %{service: {module, service_opts}} = mount, capabilities) do
    ctx = Context.new(service_opts, blob_resource: mount.blob_resource)
    check_grants!(plug, module, ctx, capabilities)
  end

  def resolve!(plug, %{service: name, blob_resource: blob_resource}, capabilities) do
    case AshStorage.Services.definition(blob_resource, name) do
      {:ok, name, {module, service_opts}} ->
        refuse_tenant_opts!(plug, inspect(name), service_opts)
        ctx = Context.new(service_opts, service: name, blob_resource: blob_resource)
        check_grants!(plug, module, ctx, capabilities)

      {:error, error} ->
        raise ArgumentError, "#{inspect(plug)}: " <> Exception.message(error)
    end
  end

  defp refuse_tenant_opts!(plug, what, service_opts) do
    if Keyword.has_key?(service_opts, :tenant_opts) do
      raise ArgumentError,
            "#{inspect(plug)}: #{what} takes its options from the tenant (`:tenant_opts`), " <>
              "and a request to the plug has a key and no tenant. Mount the plug on a " <>
              "service without `:tenant_opts`"
    end
  end

  defp check_grants!(plug, module, ctx, capabilities) do
    case Enum.reject(capabilities, &AshStorage.Pipeline.Service.granted?(module, ctx, &1)) do
      [] ->
        {module, ctx}

      missing ->
        raise ArgumentError,
              "#{inspect(plug)}: #{inspect(module)} does not grant " <>
                "#{Enum.map_join(missing, " or ", &inspect/1)}, so the plug cannot serve " <>
                "from it"
    end
  end
end
