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
  and a context for it. `AshStorage.Error.UnknownService` with the reason
  `:not_configured` when the host names none.
  """
  @spec for_target(Target.t(), Scope.t()) :: {:ok, {module(), Context.t()}} | {:error, term()}
  def for_target(%Target{service: nil} = target, _scope) do
    {:error,
     %AshStorage.Error.UnknownService{
       blob_resource: target.blob_resource,
       name: nil,
       reason: :not_configured
     }}
  end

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
  Reads `key` with `module.stream/3`. A `:range` in `opts` is passed only
  to a service that grants `:range`; to any other it is
  `AshStorage.Error.Unsupported`. A range other than `{first, last}`, with
  `first` a non-negative integer and `last` `nil` or an integer not below
  `first`, raises `ArgumentError` before any service is called.
  """
  @spec stream(module(), String.t(), Context.t(), [AshStorage.Service.stream_option()]) ::
          {:ok, Enumerable.t()} | {:error, term()}
  def stream(module, key, %Context{} = ctx, opts \\ []) do
    opts = Keyword.take(opts, [:range])
    check_range!(opts[:range])

    with :ok <- if(opts[:range], do: check_grant(module, ctx, :range, :stream), else: :ok) do
      module.stream(key, ctx, opts)
    end
  end

  defp check_range!(nil), do: :ok

  defp check_range!({first, last})
       when is_integer(first) and first >= 0 and
              (is_nil(last) or (is_integer(last) and last >= first)),
       do: :ok

  defp check_range!(range) do
    raise ArgumentError,
          "invalid :range #{inspect(range)}. Expected {first, last} with first a " <>
            "non-negative integer and last nil or an integer not below first"
  end

  @doc """
  The URL of `key` from `module.url/3`, for a service that grants `:url`;
  for any other `AshStorage.Error.Unsupported`. A result other than
  `{:ok, binary}` or `{:error, error}` is `{:error, %ArgumentError{}}`
  naming the module, and not the result, which can hold a signed URL.
  """
  @spec url(module(), String.t(), Context.t(), AshStorage.Service.UrlOptions.t()) ::
          {:ok, String.t()} | {:error, term()}
  def url(module, key, %Context{} = ctx, %AshStorage.Service.UrlOptions{} = options) do
    with :ok <- check_grant(module, ctx, :url, :url) do
      case module.url(key, ctx, options) do
        {:ok, url} = ok when is_binary(url) ->
          ok

        {:error, _} = error ->
          error

        _other ->
          {:error,
           ArgumentError.exception(
             "#{inspect(module)}.url/3 must return {:ok, url} with a binary URL, " <>
               "or {:error, error}"
           )}
      end
    end
  end

  @doc """
  The target of a direct upload of `key` from `module.direct_upload/3`. A
  result other than `{:ok, %AshStorage.DirectUpload.Target{}}` or
  `{:error, error}` is `{:error, %ArgumentError{}}` naming the module, and
  not the result, which can hold a signed URL.
  """
  @spec direct_upload(module(), String.t(), Context.t(), AshStorage.DirectUpload.Request.t()) ::
          {:ok, AshStorage.DirectUpload.Target.t()} | {:error, term()}
  def direct_upload(module, key, %Context{} = ctx, %AshStorage.DirectUpload.Request{} = request) do
    case module.direct_upload(key, ctx, request) do
      {:ok, %AshStorage.DirectUpload.Target{url: url, method: method}} = ok
      when is_binary(url) and method in [:put, :post] ->
        ok

      {:error, _} = error ->
        error

      _other ->
        {:error,
         ArgumentError.exception(
           "#{inspect(module)}.direct_upload/3 must return " <>
             "{:ok, %AshStorage.DirectUpload.Target{}} with a URL and a method of :put " <>
             "or :post, or {:error, error}"
         )}
    end
  end

  @doc """
  Reads all of `key` with `module.stream/3` into a binary. An
  `AshStorage.Error` raised in the middle of the read is returned as
  `{:error, error}`.
  """
  @spec download(module(), String.t(), Context.t()) :: {:ok, binary()} | {:error, term()}
  def download(module, key, %Context{} = ctx) do
    with {:ok, enumerable} <- module.stream(key, ctx, []) do
      collect(enumerable)
    end
  end

  @errors [
    AshStorage.Error.NotFound,
    AshStorage.Error.Denied,
    AshStorage.Error.Unavailable,
    AshStorage.Error.Invalid,
    AshStorage.Error.ChecksumMismatch,
    AshStorage.Error.Unsupported,
    AshStorage.Error.UnknownService
  ]

  @doc """
  The exceptions of `AshStorage.Error` that a service may raise in the
  middle of a read.
  """
  @spec errors() :: [module()]
  def errors, do: @errors

  defp collect(enumerable) do
    {:ok, enumerable |> Enum.into([]) |> IO.iodata_to_binary()}
  rescue
    error in @errors -> {:error, error}
  end

  @doc """
  Calls `module.upload/3` and returns the state it kept for the blob, or
  `nil`. A result other than `{:ok, map}` with no key but `:state`, whose
  state is a map, or `{:error, error}`, fails the upload with
  `{:error, %ArgumentError{}}` naming the module: a service cannot set the
  blob's attributes. The message says what kind of term was returned, not
  what it holds, since it can hold the state. The file may be stored by
  then, so the caller cleans up as after any failed upload.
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
           "#{inspect(module)}.upload/3 returned #{shape(other)}; it returns " <>
             "{:ok, %{}}, {:ok, %{state: map}} or {:error, error}"
         )}
    end
  end

  defp state(_module, nil), do: {:ok, nil}
  defp state(_module, state) when is_map(state) and not is_struct(state), do: {:ok, state}

  defp state(module, other) do
    {:error,
     ArgumentError.exception(
       "#{inspect(module)}.upload/3 returned a :state that is not a map: #{kind(other)}"
     )}
  end

  # What a result is, without what it holds: an atom, or a pair tagged with
  # one, as itself; anything else by its kind
  defp shape(atom) when is_atom(atom), do: inspect(atom)
  defp shape({tag, value}) when is_atom(tag), do: "{#{inspect(tag)}, #{kind(value)}}"
  defp shape(other), do: kind(other)

  defp kind(%struct{}), do: "a struct #{inspect(struct)}"
  defp kind(value) when is_map(value), do: "a map"
  defp kind(value) when is_list(value), do: "a list"
  defp kind(value) when is_binary(value), do: "a string"
  defp kind(value) when is_tuple(value), do: "a tuple"
  defp kind(value) when is_atom(value), do: "an atom"
  defp kind(value) when is_number(value), do: "a number"
  defp kind(_value), do: "a term of another type"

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
