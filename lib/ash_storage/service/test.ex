defmodule AshStorage.Service.Test do
  @moduledoc """
  An in-memory storage service for testing.

  Files are stored in an ETS table scoped by a configurable name, making it
  easy to use in concurrent tests. The table is automatically created on first use.

  ## Usage

  In your test config, define the services of your blob resource as it:

      config :my_app, MyApp.Storage.Blob,
        services: [primary: {AshStorage.Service.Test, []}]

  In your test helper or setup:

      AshStorage.Service.Test.start()

  To reset between tests:

      AshStorage.Service.Test.reset!()

  ## Options

  - `:name` - The name of the ETS table (default: `AshStorage.Service.Test`)

  ## Capabilities

  `:direct_upload`: `direct_upload/3` returns a URL under `:base_url`, which
  nothing receives; a test puts the bytes in with `upload/3`.
  `:logical_checksum`, `:range` and `:serve_by_key`. `:url` and
  `:url_disposition`: `url/3`
  returns `<base_url>/<key>`, and with a disposition in the URL options
  adds it, the filename and the content type to the query, for a test to
  read.
  """

  use AshStorage.Service

  @default_table __MODULE__

  @doc """
  Start the test service. Creates the ETS table if it doesn't exist.

  Should be called in `test_helper.exs` or test setup.
  """
  def start(opts \\ []) do
    table = Keyword.get(opts, :name, @default_table)

    if :ets.whereis(table) == :undefined do
      :ets.new(table, [:named_table, :public, :set])
    end

    :ok
  end

  @doc """
  Reset the test service, clearing all stored files.
  """
  def reset!(opts \\ []) do
    table = Keyword.get(opts, :name, @default_table)

    if :ets.whereis(table) != :undefined do
      :ets.delete_all_objects(table)
    end

    :ok
  end

  @doc """
  List all keys currently stored in the test service.
  """
  def list_keys(opts \\ []) do
    table = Keyword.get(opts, :name, @default_table)
    ensure_started!(table)

    :ets.tab2list(table)
    |> Enum.map(fn {key, _data} -> key end)
  end

  @impl true
  def capabilities(_ctx),
    do: [:direct_upload, :logical_checksum, :range, :serve_by_key, :url, :url_disposition]

  @impl true
  def upload(key, %AshStorage.Service.Source{} = source, %AshStorage.Service.Context{} = ctx) do
    data = AshStorage.Service.Source.binary(source)
    {:sha256, expected} = source.checksum

    # what would be stored is compared with the source, and nothing is
    # stored on a mismatch
    case sha256(data) do
      ^expected ->
        :ok = do_upload(key, data, ctx.service_opts)
        {:ok, %{}}

      actual ->
        {:error,
         %AshStorage.Error.ChecksumMismatch{
           service: ctx.service,
           operation: :upload,
           key: key,
           algorithm: :sha256,
           expected: expected,
           actual: actual
         }}
    end
  end

  @impl true
  def stream(key, %AshStorage.Service.Context{} = ctx, opts) do
    case named(do_download(key, ctx.service_opts), ctx) do
      {:ok, data} -> {:ok, data |> slice(Keyword.get(opts, :range)) |> chunks()}
      {:error, error} -> {:error, %{error | operation: :stream}}
    end
  end

  defp slice(data, nil), do: data
  defp slice(data, {first, _last}) when first >= byte_size(data), do: ""
  defp slice(data, {first, nil}), do: binary_part(data, first, byte_size(data) - first)

  defp slice(data, {first, last}),
    do: binary_part(data, first, max(min(last, byte_size(data) - 1) - first + 1, 0))

  defp chunks(""), do: []
  defp chunks(data), do: [data]

  @doc """
  Download a file from the test store. Convenience for tests that takes keyword opts.
  """
  def download(key, opts) when is_list(opts) do
    do_download(key, opts)
  end

  @impl true
  def delete(key, %AshStorage.Service.Context{} = ctx) do
    do_delete(key, ctx.service_opts)
  end

  @doc """
  Check if a file exists in the test store. Convenience for tests that takes keyword opts.
  """
  def exists?(key, opts) when is_list(opts) do
    do_exists?(key, opts)
  end

  # Reports the MD5, as S3 does for an object a client uploaded: a direct
  # upload is confirmed against a declared MD5
  # sobelow_skip ["Crypto.WeakHash"]
  @impl true
  def head(key, %AshStorage.Service.Context{} = ctx) do
    case named(do_download(key, ctx.service_opts), ctx) do
      {:ok, data} ->
        {:ok,
         %{
           byte_size: byte_size(data),
           checksum: {:md5, Base.encode64(:erlang.md5(data))},
           content_type: nil
         }}

      {:error, error} ->
        {:error, %{error | operation: :head}}
    end
  end

  @doc """
  Check if a file exists in the test store using the default table.
  """
  def exists?(key) do
    do_exists?(key, [])
  end

  @impl true
  def url(key, %AshStorage.Service.Context{} = ctx, %AshStorage.Service.UrlOptions{} = options) do
    base_url = Keyword.get(ctx.service_opts, :base_url, "http://test.local/storage")
    {:ok, "#{base_url}/#{key}" <> response_query(options)}
  end

  defp response_query(%{disposition: nil}), do: ""

  defp response_query(options) do
    query =
      [
        {"disposition", Atom.to_string(options.disposition)},
        {"filename", options.filename},
        {"content_type", options.content_type}
      ]
      |> Enum.reject(&is_nil(elem(&1, 1)))

    "?" <> URI.encode_query(query)
  end

  # A declared MD5 is compared at confirmation with the MD5 `head/2` reports
  @impl true
  def direct_upload(
        key,
        %AshStorage.Service.Context{} = ctx,
        %AshStorage.DirectUpload.Request{} = request
      ) do
    base_url = Keyword.get(ctx.service_opts, :base_url, "http://test.local/storage")

    {:ok,
     %AshStorage.DirectUpload.Target{
       url: "#{base_url}/direct/#{key}",
       method: :put,
       headers: %{
         "content-type" =>
           Keyword.get(ctx.service_opts, :content_type, "application/octet-stream")
       },
       checksum_algorithm: if(match?({:md5, _}, request.checksum), do: :md5)
     }}
  end

  # -- Internal helpers --

  defp do_upload(key, data, opts) do
    table = Keyword.get(opts, :name, @default_table)
    ensure_started!(table)
    :ets.insert(table, {key, data})
    :ok
  end

  defp named({:error, error}, ctx), do: {:error, %{error | service: ctx.service}}
  defp named(result, _ctx), do: result

  defp do_download(key, opts) do
    table = Keyword.get(opts, :name, @default_table)
    ensure_started!(table)

    case :ets.lookup(table, key) do
      [{^key, data}] -> {:ok, data}
      [] -> {:error, %AshStorage.Error.NotFound{operation: :download, key: key}}
    end
  end

  defp do_delete(key, opts) do
    table = Keyword.get(opts, :name, @default_table)
    ensure_started!(table)
    :ets.delete(table, key)
    :ok
  end

  defp do_exists?(key, opts) do
    table = Keyword.get(opts, :name, @default_table)
    ensure_started!(table)
    :ets.member(table, key)
  end

  defp ensure_started!(table) do
    if :ets.whereis(table) == :undefined do
      :ets.new(table, [:named_table, :public, :set])
    end
  end

  defp sha256(data), do: Base.encode64(:crypto.hash(:sha256, data))
end
