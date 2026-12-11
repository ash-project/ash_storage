defmodule AshStorage.Pipeline.Service do
  @moduledoc false
  # The service a call uses, and the context for it. `for_target/2` is for a
  # new upload under an attachment: the service the host names.
  # `for_blob/3` is for anything done to an existing blob.

  alias AshStorage.Pipeline.{Scope, Target}
  alias AshStorage.Service.Context

  @doc """
  The service the target's attachment names, resolved on its blob resource,
  and a context for it. `{:error, :no_service_configured}` when the host
  names none.
  """
  @spec for_target(Target.t(), Scope.t()) :: {:ok, {module(), Context.t()}} | {:error, term()}
  def for_target(%Target{service: nil}, _scope), do: {:error, :no_service_configured}

  def for_target(%Target{} = target, %Scope{} = scope) do
    with {:ok, {module, opts}} <- definition(target) do
      {:ok, {module, context(opts, scope, target)}}
    end
  end

  @doc """
  The service that stored `blob`, and a context for it built from the
  options persisted on it. When `target` is given and its service is the
  blob's module, the persisted options are merged over the target's, so that
  options that are not persisted (credentials, for example) are still there.
  """
  @spec for_blob(struct(), Scope.t(), Target.t() | nil) ::
          {:ok, {module(), Context.t()}} | {:error, term()}
  def for_blob(blob, %Scope{} = scope, target \\ nil) do
    persisted = Target.persisted_service_opts(blob)

    service_opts =
      with %Target{} <- target,
           {:ok, {module, live_opts}} when module == blob.service_name <- definition(target) do
        Keyword.merge(live_opts, persisted)
      else
        _ -> persisted
      end

    {:ok, {blob.service_name, context(service_opts, scope, target)}}
  end

  # The definition of the target's service. The `:mirrors` option of a
  # definition is expanded into a Mirror.
  defp definition(%Target{service: nil}), do: {:error, :no_service_configured}

  defp definition(%Target{blob_resource: blob_resource, service: name}) do
    with {:ok, definition} <- AshStorage.Services.fetch(blob_resource, name) do
      {:ok, AshStorage.Service.Mirror.expand_sugar(definition)}
    end
  end

  defp context(service_opts, scope, target) do
    Context.new(service_opts,
      resource: target && target.resource,
      attachment: target && target.attachment,
      actor: scope.actor,
      tenant: scope.tenant
    )
  end
end
