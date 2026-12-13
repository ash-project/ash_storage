defmodule AshStorage.Test.StatefulService do
  @moduledoc false
  # The test service, keeping a state for each file it stores:
  # `%{"stored_as" => key}`, except for the content "STATELESS", for which it
  # keeps none, and "ATTRIBUTES", for which its result also names
  # `:metadata`, which a service may not set, and "VANISH", for which it
  # destroys the row of the blob it stores, so that the write after the
  # upload fails (a variant's content: the row of a source is needed to
  # remove it again). Every call records the `ctx.state` it got, for `seen/2`,
  # and `upload/3` the source, for `source/1`.
  use AshStorage.Test.DelegatingService

  @table __MODULE__

  @impl true
  def upload(key, source, ctx) do
    record(:upload, key, ctx)
    :ets.insert(table(), {{:source, key}, source})
    # the test service refuses a source whose checksum does not match
    with {:ok, %{}} <- AshStorage.Service.Test.upload(key, source, ctx) do
      case AshStorage.Service.Source.binary(source) do
        "STATELESS" -> {:ok, %{}}
        "VANISH" -> vanish(key, ctx)
        "ATTRIBUTES" -> {:ok, %{state: %{"stored_as" => key}, metadata: %{"from" => "service"}}}
        _ -> {:ok, %{state: %{"stored_as" => key}}}
      end
    end
  end

  @impl true
  def stream(key, ctx, opts) do
    record(:download, key, ctx)
    AshStorage.Service.Test.stream(key, ctx, opts)
  end

  @impl true
  def head(key, ctx) do
    record(:head, key, ctx)
    AshStorage.Service.Test.head(key, ctx)
  end

  @impl true
  def delete(key, ctx) do
    record(:delete, key, ctx)
    AshStorage.Service.Test.delete(key, ctx)
  end

  @impl true
  def url(key, ctx, options) do
    record(:url, key, ctx)
    AshStorage.Service.Test.url(key, ctx, options)
  end

  defp vanish(key, ctx) do
    require Ash.Query

    ctx.blob_resource
    |> Ash.Query.filter(key == ^key)
    |> Ash.read!(action: :read_blobs, authorize?: false)
    |> Enum.each(&Ash.destroy!(&1, action: :destroy_blob, authorize?: false))

    {:ok, %{state: %{"stored_as" => key}}}
  end

  @doc "The keys `upload/3` got the content `content` for."
  def keys_for(content) do
    for {{:source, key}, source} <- :ets.tab2list(table()),
        AshStorage.Service.Source.binary(source) == content,
        do: key
  end

  @doc "The source the last `upload/3` of `key` got."
  def source(key) do
    [{_, source}] = :ets.lookup(table(), {:source, key})
    source
  end

  @doc "The `ctx.state` the last `operation` on `key` got, or `:none`."
  def seen(operation, key) do
    case :ets.lookup(table(), {operation, key}) do
      [{_, state}] -> state
      [] -> :none
    end
  end

  defp record(operation, key, ctx), do: :ets.insert(table(), {{operation, key}, ctx.state})

  defp table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set])
    end

    @table
  rescue
    # another process created it first
    ArgumentError -> @table
  end
end
