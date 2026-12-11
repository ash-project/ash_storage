defmodule AshStorage.Service.Mirror do
  @moduledoc """
  A composite storage service that fans uploads and deletes out to a list of
  child services for redundancy.

  ## Configuration

      services do
        service :primary,
                {AshStorage.Service.Mirror,
                 services: [
                   {AshStorage.Service.S3, bucket: "primary"},
                   {AshStorage.Service.S3, bucket: "backup", region: "eu-west-1"}
                 ]}
      end

  The first child is the *primary*. All write operations fan out to every
  child sequentially in declaration order; reads, `url/2`, and `direct_upload/2`
  go through the primary (with read-time fall-through to secondaries on
  `AshStorage.Error.NotFound`).

  ## Semantics

  | Operation         | Behaviour                                                   |
  |-------------------|-------------------------------------------------------------|
  | `upload/3`        | Each child in order. First error halts and propagates.      |
  | `delete/2`        | Each child in order. First error halts and propagates.      |
  | `download/2`      | Primary first; on `NotFound` fall through to secondaries.   |
  | `exists?/2`       | Primary first; same fall-through as `download/2`.           |
  | `url/2`           | Primary only.                                               |
  | `direct_upload/2` | Primary only.                                               |

  Read errors other than `AshStorage.Error.NotFound` are not swallowed — they
  propagate immediately.

  ## Partial-failure cleanup

  If `upload/3` fails on a non-first child, it does **not** delete the bytes
  written to earlier children; the strict fail-fast model keeps the runtime
  semantics simple. An attach whose upload fails removes its blob again with
  the host's service options, and that delete goes to every child, so the
  earlier children's copies go with it. A `delete/2` that fails on a child
  leaves the blob marked for purge; see below for what a later purge has.

  ## Runtime-config requirement

  Mirror is configured at runtime via the blob resource's `services` section
  or app config. The blob row stores `service_name: AshStorage.Service.Mirror` with an
  empty `service_opts` map — the child services are *not* persisted. This
  means:

  - Synchronous attach/upload/url/download/delete work normally — the live
    config is in scope.
  - A purge that starts from the blob row has only the stored options and
    fails with a clear error: with a `:purge_blob` trigger that is every
    purge, and `AshStorage.Operations.purge_marked/2` always (#78).

  ## Limitations

  - Wrapping services that return `{:ok, extra_blob_attrs}` from `upload/3`
    (e.g. an encryption layer) are not supported beyond the primary. Only the
    primary's extra attrs are written to the blob row; if a secondary returns
    a differing map a `Logger.warning/1` is emitted.

  ## Options

  - `:services` - (required) ordered list of `{module, opts}` tuples; the first
    is treated as the primary.

  ## `:mirrors` sugar

  As a shorthand, you can decorate any service definition with a `:mirrors`
  option and it will be expanded into a Mirror automatically:

      service :primary,
              {AshStorage.Service.S3,
               bucket: "primary", mirrors: [{AshStorage.Service.S3, bucket: "backup"}]}

  is equivalent to:

      service :primary,
              {AshStorage.Service.Mirror,
               services: [
                 {AshStorage.Service.S3, bucket: "primary"},
                 {AshStorage.Service.S3, bucket: "backup"}
               ]}

  The expansion happens each time the service is resolved for an upload; the
  rest of the system sees a plain Mirror definition. An empty or absent `:mirrors` list is a no-op.
  """

  require Logger

  @behaviour AshStorage.Service

  alias AshStorage.Service.Context

  @doc """
  Expand the `:mirrors` sugar on a `{module, opts}` service tuple.

  If `opts` includes a non-empty `:mirrors` list, returns a Mirror tuple whose
  primary is the original service (with `:mirrors` stripped) and whose
  secondaries are the listed mirrors. Otherwise returns the input tuple
  unchanged (with `:mirrors` stripped if it was present but empty).
  """
  @spec expand_sugar({module(), keyword()}) :: {module(), keyword()}
  def expand_sugar({mod, opts}) when is_atom(mod) and is_list(opts) do
    case Keyword.pop(opts, :mirrors) do
      {nil, _} ->
        {mod, opts}

      {[], remaining} ->
        {mod, remaining}

      {mirrors, remaining} when is_list(mirrors) ->
        {__MODULE__, services: [{mod, remaining} | mirrors]}
    end
  end

  def expand_sugar(other), do: other

  @impl true
  def upload(key, data, %Context{} = ctx) do
    children = children!(ctx)
    [primary | _] = children

    result =
      children
      |> Enum.reduce_while({:ok, %{}}, fn child, {:ok, primary_attrs} ->
        child_ctx = build_child_ctx(child, ctx)

        case child.module.upload(key, data, child_ctx) do
          :ok ->
            {:cont, {:ok, primary_attrs}}

          {:ok, attrs} when is_map(attrs) ->
            if child == primary do
              {:cont, {:ok, attrs}}
            else
              if attrs != primary_attrs and primary_attrs != %{} do
                Logger.warning(
                  "AshStorage.Service.Mirror: secondary #{inspect(child.module)} " <>
                    "returned extra blob attrs that differ from the primary's. " <>
                    "Only the primary's attrs are persisted."
                )
              end

              {:cont, {:ok, primary_attrs}}
            end

          {:error, _} = error ->
            {:halt, error}
        end
      end)

    case result do
      {:ok, attrs} when map_size(attrs) == 0 -> :ok
      other -> other
    end
  end

  @impl true
  def download(key, %Context{} = ctx) do
    try_in_order(children!(ctx), key, & &1.module.download(key, build_child_ctx(&1, ctx)))
  end

  @impl true
  def exists?(key, %Context{} = ctx) do
    try_in_order_exists(children!(ctx), & &1.module.exists?(key, build_child_ctx(&1, ctx)))
  end

  @impl true
  def delete(key, %Context{} = ctx) do
    children!(ctx)
    |> Enum.reduce_while(:ok, fn child, :ok ->
      case child.module.delete(key, build_child_ctx(child, ctx)) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @impl true
  def url(key, %Context{} = ctx) do
    primary = primary!(ctx)
    primary.module.url(key, build_child_ctx(primary, ctx))
  end

  @impl true
  def direct_upload(key, %Context{} = ctx) do
    primary = primary!(ctx)
    primary.module.direct_upload(key, build_child_ctx(primary, ctx))
  end

  # -- internal --

  defp children!(%Context{service_opts: opts}) do
    case Keyword.fetch(opts, :services) do
      {:ok, []} ->
        raise ArgumentError,
              "AshStorage.Service.Mirror requires at least one child service in :services"

      {:ok, list} ->
        Enum.map(list, fn {mod, child_opts} when is_atom(mod) and is_list(child_opts) ->
          %{module: mod, opts: child_opts}
        end)

      :error ->
        raise ArgumentError,
              "AshStorage.Service.Mirror was invoked without a :services list in service_opts. " <>
                "Mirror requires runtime configuration via the resource's `storage` DSL or app " <>
                "config; it is not persisted on the blob row, so a purge that starts from the " <>
                "row (the :purge_blob job, purge_marked/2) does not have it (#78)."
    end
  end

  defp primary!(ctx) do
    [primary | _] = children!(ctx)
    primary
  end

  defp build_child_ctx(child, %Context{} = parent) do
    %{parent | service_opts: child.opts}
  end

  defp try_in_order([], key, _fun),
    do: {:error, %AshStorage.Error.NotFound{operation: :download, key: key}}

  defp try_in_order([child | rest], key, fun) do
    case fun.(child) do
      {:ok, _} = ok -> ok
      {:error, %AshStorage.Error.NotFound{}} -> try_in_order(rest, key, fun)
      {:error, _} = error -> error
    end
  end

  defp try_in_order_exists([], _fun), do: {:ok, false}

  defp try_in_order_exists([child | rest], fun) do
    case fun.(child) do
      {:ok, true} -> {:ok, true}
      {:ok, false} -> try_in_order_exists(rest, fun)
      {:error, %AshStorage.Error.NotFound{}} -> try_in_order_exists(rest, fun)
      {:error, _} = error -> error
    end
  end
end
