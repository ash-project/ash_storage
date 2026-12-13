defmodule AshStorage.Service.Mirror do
  @moduledoc """
  A storage service that keeps a file in several registered services of the
  same blob resource, for redundancy.

  ## Configuration

  A Mirror names its children: a `primary:` and its `mirrors:`, each a
  service the blob resource declares.

      services do
        service :primary, {AshStorage.Service.S3, bucket: "primary"}
        service :backup, {AshStorage.Service.S3, bucket: "backup", region: "eu-west-1"}
        service :durable, {AshStorage.Service.Mirror, primary: :primary, mirrors: [:backup]}
      end

  Hosts name the Mirror (`service :durable`), and a blob's row holds its
  name. Each child is resolved by its name each time the Mirror calls it, so
  a child defined in the configuration is the one the configuration gives,
  and a child with `:tenant_opts` gets the same tenant as the Mirror. A
  child that is not declared, the Mirror itself, another Mirror, or a child
  named twice is reported when the resource compiles, for a Mirror in its
  `services` section, and by `AshStorage.Services.validate!/1`, for one in
  the configuration. A child that resolves to a Mirror when the Mirror is
  used fails the call with `AshStorage.Error.Invalid`, whose reason is
  `{:mirror_as_child, name}`, before any child is called.

  Only a Mirror reads `:mirrors` and `:services`: either option on the
  definition of another service is reported in the same two places.

  ## Semantics

  | Operation | Behaviour |
  |---|---|
  | `upload/3` | The primary, then each mirror in order. The first error stops it and is returned. |
  | `delete/2` | Every child, whatever the others answer; then the first error, if any. |
  | `download/2`, `stream_download/2`, `head/2`, `exists?/2` | The primary; at `AshStorage.Error.NotFound` the next child. Other errors are returned as they are. |
  | `url/2` | The primary's. |
  | `direct_upload/2` | The primary's. |

  ## Partial-failure cleanup

  If `upload/3` fails on a mirror, the bytes written to the children before
  it are not deleted. An attach whose upload fails removes its blob again,
  and that delete goes to every child, so the earlier children's copies go
  with it. A `delete/2` that fails on a child leaves the blob marked for
  purge, and a later purge tries every child again.

  ## A blob's row names the Mirror

  A blob's row holds the name the Mirror is declared under, and every
  operation on the blob resolves that name, so a purge that starts from the
  row, the `:purge_blob` job or `AshStorage.Operations.purge_marked/2`,
  reaches every child as it is configured then.

  ## Limitations

  - Of what the children's `upload/3` return beyond `:ok`, only the
    primary's is kept on the blob row.

  ## Options

  - `:primary` - (required) the name of the service that reads go to first
  - `:mirrors` - the names of the services that hold copies, in order
    (default: `[]`)
  """

  @behaviour AshStorage.Service

  alias AshStorage.Error.NotFound
  alias AshStorage.Service.Context
  alias AshStorage.Services

  @doc false
  # What is wrong with a service that is not a Mirror and is defined with a
  # Mirror's options: they would be ignored, and the copies with them
  @spec stray_option_problems(atom(), module(), keyword()) :: [String.t()]
  def stray_option_problems(_name, __MODULE__, _opts), do: []

  def stray_option_problems(name, module, opts) do
    for key <- [:mirrors, :services], Keyword.has_key?(opts, key) do
      "#{inspect(name)} is defined with `#{inspect(key)}`, which #{inspect(module)} does not " <>
        "read: only #{inspect(__MODULE__)} keeps copies. Declare a Mirror that names it, " <>
        "`service :durable, {#{inspect(__MODULE__)}, primary: #{inspect(name)}, mirrors: [:other]}`"
    end
  end

  @doc false
  # What is wrong with the Mirror declared as `name` with `opts`, given the
  # declared names and the module each is defined with (`nil` when unknown)
  @spec problems(atom(), keyword(), [atom()], (atom() -> module() | nil)) :: [String.t()]
  def problems(name, opts, declared, module_of) do
    primary = Keyword.get(opts, :primary)
    mirrors = Keyword.get(opts, :mirrors, [])

    cond do
      Keyword.has_key?(opts, :services) ->
        [
          "the Mirror #{inspect(name)} lists its children under `:services`; name them " <>
            "instead, `primary: :name, mirrors: [:other]`"
        ]

      not is_atom(primary) or is_nil(primary) or not is_list(mirrors) or
          not Enum.all?(mirrors, &is_atom/1) ->
        [
          "the Mirror #{inspect(name)} needs `primary:` with the name of a declared service, " <>
            "and `mirrors:` with a list of names"
        ]

      true ->
        children = [primary | mirrors]

        twice =
          for {child, count} <- Enum.frequencies(children), count > 1 do
            "the Mirror #{inspect(name)} names #{inspect(child)} more than once"
          end

        Enum.flat_map(Enum.uniq(children), &child_problems(name, &1, declared, module_of)) ++
          twice
    end
  end

  defp child_problems(name, name, _declared, _module_of),
    do: ["the Mirror #{inspect(name)} names itself as a child"]

  defp child_problems(name, child, declared, module_of) do
    cond do
      child not in declared ->
        [
          "the Mirror #{inspect(name)} names #{inspect(child)}, which the blob resource " <>
            "does not declare"
        ]

      module_of.(child) == __MODULE__ ->
        [
          "the Mirror #{inspect(name)} names #{inspect(child)}, which is a Mirror; a Mirror's " <>
            "children cannot be Mirrors"
        ]

      true ->
        []
    end
  end

  @impl true
  def upload(key, data, %Context{} = ctx) do
    with {:ok, [{primary, primary_ctx} | mirrors]} <- children(ctx, :upload),
         {:ok, result} <- upload_child(primary, key, data, primary_ctx),
         :ok <- upload_mirrors(mirrors, key, data) do
      result
    end
  end

  defp upload_child(module, key, data, ctx) do
    case module.upload(key, data, ctx) do
      :ok -> {:ok, :ok}
      {:ok, attrs} = result when is_map(attrs) -> {:ok, result}
      {:error, _} = error -> error
    end
  end

  defp upload_mirrors(mirrors, key, data) do
    Enum.reduce_while(mirrors, :ok, fn {module, ctx}, :ok ->
      case upload_child(module, key, data, ctx) do
        {:ok, _result} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @impl true
  def download(key, %Context{} = ctx),
    do:
      first_found(ctx, :download, key, fn module, child_ctx -> module.download(key, child_ctx) end)

  @impl true
  def stream_download(key, %Context{} = ctx) do
    first_found(ctx, :stream_download, key, fn module, child_ctx ->
      if function_exported?(module, :stream_download, 2) do
        module.stream_download(key, child_ctx)
      else
        with {:ok, data} <- module.download(key, child_ctx), do: {:ok, [data]}
      end
    end)
  end

  @impl true
  def head(key, %Context{} = ctx) do
    first_found(ctx, :head, key, fn module, child_ctx ->
      if function_exported?(module, :head, 2) do
        module.head(key, child_ctx)
      else
        case module.exists?(key, child_ctx) do
          {:ok, true} ->
            {:ok, %{etag: nil, content_md5: nil, byte_size: nil}}

          {:ok, false} ->
            {:error, %NotFound{service: child_ctx.service, operation: :head, key: key}}

          {:error, _} = error ->
            error
        end
      end
    end)
  end

  @impl true
  def exists?(key, %Context{} = ctx) do
    result =
      first_found(ctx, :exists?, key, fn module, child_ctx ->
        case module.exists?(key, child_ctx) do
          {:ok, false} -> {:error, %NotFound{operation: :exists?, key: key}}
          other -> other
        end
      end)

    case result do
      {:error, %NotFound{}} -> {:ok, false}
      other -> other
    end
  end

  @impl true
  def delete(key, %Context{} = ctx) do
    with {:ok, children} <- children(ctx, :delete) do
      children
      |> Enum.map(fn {module, child_ctx} -> module.delete(key, child_ctx) end)
      |> Enum.find(:ok, &match?({:error, _}, &1))
    end
  end

  @impl true
  def url(key, %Context{} = ctx) do
    case children(ctx, :url) do
      {:ok, [{module, child_ctx} | _]} -> module.url(key, child_ctx)
      {:error, error} -> raise error
    end
  end

  @impl true
  def direct_upload(key, %Context{} = ctx) do
    with {:ok, [{module, child_ctx} | _]} <- children(ctx, :direct_upload) do
      module.direct_upload(key, child_ctx)
    end
  end

  # The children, primary first, each resolved by name with its context. A
  # child that resolves to a Mirror, this one or another, is an error before
  # any child is called: calling it could recurse without end.
  defp children(%Context{service_opts: opts} = ctx, operation) do
    names = [Keyword.get(opts, :primary) | Keyword.get(opts, :mirrors, [])]

    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, children} ->
      case Services.child(ctx, name) do
        {:ok, {__MODULE__, _child_ctx}} ->
          {:halt,
           {:error,
            %AshStorage.Error.Invalid{
              service: ctx.service,
              operation: operation,
              reason: {:mirror_as_child, to_string(name)}
            }}}

        {:ok, child} ->
          {:cont, {:ok, children ++ [child]}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  # The first child's answer that is not NotFound, or NotFound from the
  # Mirror when every child answers it
  defp first_found(ctx, operation, key, fun) do
    with {:ok, children} <- children(ctx, operation) do
      Enum.reduce_while(children, not_found(ctx, operation, key), fn {module, child_ctx}, acc ->
        case fun.(module, child_ctx) do
          {:error, %NotFound{}} -> {:cont, acc}
          result -> {:halt, result}
        end
      end)
    end
  end

  defp not_found(ctx, operation, key),
    do: {:error, %NotFound{service: ctx.service, operation: operation, key: key}}
end
