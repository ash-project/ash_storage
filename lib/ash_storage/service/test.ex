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
  nothing receives, and records what the request declared; a test sends the
  bytes to the target with `put_direct/2`, which holds them to it.
  `:logical_checksum`, `:range` and `:serve_by_key`. `:url` and
  `:url_disposition`: `url/3`
  returns `<base_url>/<key>`, and with a disposition in the URL options
  adds it, the filename and the content type to the query, for a test to
  read; with an `expires_in` in the URL options, it adds that too.
  """

  use AshStorage.Service

  @default_table __MODULE__

  # The direct uploads prepared, by the URL of their target, for every
  # table: `{url, table, key, request, expires_at}`, and
  # `{{:sha256, table, key}, true}` for a file `put_direct/2` stored
  # against a declared SHA-256
  @direct_uploads Module.concat(__MODULE__, DirectUploads)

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

    if :ets.whereis(@direct_uploads) != :undefined do
      :ets.match_delete(@direct_uploads, {:_, table, :_, :_, :_})
      :ets.match_delete(@direct_uploads, {{:sha256, table, :_}, :_})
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
        forget_sha256(key, ctx.service_opts)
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
    forget_sha256(key, ctx.service_opts)
    do_delete(key, ctx.service_opts)
  end

  @doc """
  Check if a file exists in the test store. Convenience for tests that takes keyword opts.
  """
  def exists?(key, opts) when is_list(opts) do
    do_exists?(key, opts)
  end

  # Reports the MD5, as S3 does for an object a client uploaded: a direct
  # upload is confirmed against a declared MD5. A file `put_direct/2`
  # stored against a declared SHA-256 reports its SHA-256, so that the
  # confirmation compares in the algorithm that was declared
  @impl true
  def head(key, %AshStorage.Service.Context{} = ctx) do
    case named(do_download(key, ctx.service_opts), ctx) do
      {:ok, data} ->
        {:ok,
         %{
           byte_size: byte_size(data),
           checksum: reported_checksum(key, data, ctx.service_opts),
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

  # The URL carries what it was asked for: the response's headers when a
  # disposition is given, and the limit on its life when one is given
  defp response_query(options) do
    query =
      case options.disposition do
        nil ->
          []

        disposition ->
          [
            {"disposition", Atom.to_string(disposition)},
            {"filename", options.filename},
            {"content_type", options.content_type}
          ]
      end

    query =
      (query ++ [{"expires_in", options.expires_in}])
      |> Enum.reject(&is_nil(elem(&1, 1)))

    if query == [], do: "", else: "?" <> URI.encode_query(query)
  end

  # The target names what the request declared, as headers a client sends,
  # and `put_direct/2` holds the body to it. A declared checksum is
  # compared by `put_direct/2`, and again at confirmation with the one
  # `head/2` reports.
  @impl true
  def direct_upload(
        key,
        %AshStorage.Service.Context{} = ctx,
        %AshStorage.DirectUpload.Request{} = request
      ) do
    base_url = Keyword.get(ctx.service_opts, :base_url, "http://test.local/storage")
    url = "#{base_url}/direct/#{key}"
    expires_at = if request.expires_in, do: DateTime.add(DateTime.utc_now(), request.expires_in)

    ensure_direct_uploads!()

    :ets.insert(
      @direct_uploads,
      {url, table(ctx.service_opts), key, request, expires_at}
    )

    {:ok,
     %AshStorage.DirectUpload.Target{
       url: url,
       method: :put,
       headers: direct_headers(request),
       expires_at: expires_at,
       checksum_algorithm: checksum_algorithm(request.checksum)
     }}
  end

  @doc """
  Sends `body` to the target of a direct upload, as a client does, and
  stores it if it is what was prepared.

  `target` is the `AshStorage.DirectUpload` that
  `AshStorage.Operations.prepare_direct_upload/3` returned, or the
  `AshStorage.DirectUpload.Target` of `direct_upload/3`. Its headers are
  sent as they are; change them to send what a client would. The body is
  refused, and nothing is stored, when:

  - `:used` — a file is stored under the target's key. This is stricter
    than S3, whose targets take another upload while they are valid; on
    Azurite, an Azure target refuses a second upload as well. Once the file
    is deleted, the target takes an upload again while it is valid, as an
    Azure target does on Azurite;
  - `:expired` — the target's `:expires_at` has passed;
  - `:byte_size` — its size is not the declared size;
  - `:content_type` — the `content-type` header is not the declared type;
  - `:checksum` — it does not match the declared checksum.

  Raises `ArgumentError` for a target that `direct_upload/3` did not return.
  """
  @spec put_direct(
          AshStorage.DirectUpload.t() | AshStorage.DirectUpload.Target.t(),
          iodata()
        ) :: :ok | {:error, :used | :expired | :byte_size | :content_type | :checksum}
  def put_direct(%{url: url, headers: headers}, body) do
    body = IO.iodata_to_binary(body)
    ensure_direct_uploads!()

    case :ets.lookup(@direct_uploads, url) do
      [{^url, table, key, request, expires_at}] ->
        with :ok <- vacant(key, table),
             :ok <- in_time(expires_at),
             :ok <- declared_size(body, request.byte_size),
             :ok <- declared_type(headers, request.content_type),
             :ok <- declared_checksum(body, request.checksum) do
          :ok = do_upload(key, body, name: table)
          remember_checksum(table, key, request.checksum)
          :ok
        end

      [] ->
        raise ArgumentError,
              "no direct upload of #{inspect(__MODULE__)} was prepared for #{inspect(url)}"
    end
  end

  defp direct_headers(request) do
    %{"content-type" => request.content_type || "application/octet-stream"}
    |> put_header("content-length", request.byte_size && Integer.to_string(request.byte_size))
    |> put_header("content-md5", match?({:md5, _}, request.checksum) && elem(request.checksum, 1))
    |> put_header(
      "x-checksum-sha256",
      match?({:sha256, _}, request.checksum) && elem(request.checksum, 1)
    )
  end

  defp put_header(headers, _name, value) when value in [nil, false], do: headers
  defp put_header(headers, name, value), do: Map.put(headers, name, value)

  defp checksum_algorithm({algorithm, _}) when algorithm in [:md5, :sha256], do: algorithm
  defp checksum_algorithm(_checksum), do: nil

  defp vacant(key, table),
    do: if(do_exists?(key, name: table), do: {:error, :used}, else: :ok)

  defp in_time(nil), do: :ok

  defp in_time(expires_at) do
    if DateTime.compare(DateTime.utc_now(), expires_at) == :gt,
      do: {:error, :expired},
      else: :ok
  end

  defp declared_size(_body, nil), do: :ok
  defp declared_size(body, size) when byte_size(body) == size, do: :ok
  defp declared_size(_body, _size), do: {:error, :byte_size}

  defp declared_type(headers, type) do
    if Map.get(headers, "content-type") == (type || "application/octet-stream"),
      do: :ok,
      else: {:error, :content_type}
  end

  # sobelow_skip ["Crypto.WeakHash"]
  defp declared_checksum(body, {:md5, expected}) do
    if Base.encode64(:erlang.md5(body)) == expected, do: :ok, else: {:error, :checksum}
  end

  defp declared_checksum(body, {:sha256, expected}) do
    if sha256(body) == expected, do: :ok, else: {:error, :checksum}
  end

  defp declared_checksum(_body, nil), do: :ok

  defp remember_checksum(table, key, {:sha256, _}),
    do: :ets.insert(@direct_uploads, {{:sha256, table, key}, true})

  defp remember_checksum(table, key, _checksum),
    do: :ets.delete(@direct_uploads, {:sha256, table, key})

  defp forget_sha256(key, opts) do
    if :ets.whereis(@direct_uploads) != :undefined,
      do: :ets.delete(@direct_uploads, {:sha256, table(opts), key})
  end

  # sobelow_skip ["Crypto.WeakHash"]
  defp reported_checksum(key, data, opts) do
    if :ets.whereis(@direct_uploads) != :undefined and
         :ets.member(@direct_uploads, {:sha256, table(opts), key}),
       do: {:sha256, sha256(data)},
       else: {:md5, Base.encode64(:erlang.md5(data))}
  end

  defp table(opts), do: Keyword.get(opts, :name, @default_table)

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

  # The table of direct uploads is shared by every test, so a process that
  # lives as long as the VM owns it, not the test that made it first
  defp ensure_direct_uploads! do
    if :ets.whereis(@direct_uploads) == :undefined do
      caller = self()
      ref = make_ref()

      spawn(fn ->
        owner? =
          try do
            :ets.new(@direct_uploads, [:named_table, :public, :set])
            true
          rescue
            ArgumentError -> false
          end

        send(caller, ref)
        if owner?, do: Process.sleep(:infinity)
      end)

      receive do
        ^ref -> :ok
      end
    end

    :ok
  end

  defp ensure_started!(table) do
    if :ets.whereis(table) == :undefined do
      :ets.new(table, [:named_table, :public, :set])
    end
  end

  defp sha256(data), do: Base.encode64(:crypto.hash(:sha256, data))
end
