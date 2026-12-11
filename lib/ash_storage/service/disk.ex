defmodule AshStorage.Service.Disk do
  @moduledoc """
  A storage service that stores files on the local filesystem.

  ## Configuration

      services do
        service :local, {AshStorage.Service.Disk, root: "priv/storage", base_url: "/files"}
      end

  Files are served by `AshStorage.Plug.DiskServe` mounted at `base_url`. By
  default they are sent as downloads; see the plug's `:inline` option and
  [Serving files](serving.md).

  Without a `:secret`, `url/2` returns `<base_url>/<key>`. When a filename is
  known, from the `:filename` option or the context's `:filename` (the URL
  calculations set it to the blob's filename), it is added as a `filename`
  query parameter, which the plug uses for the download name and to guess the
  content type.

  With a `:secret`, `url/2` returns `<base_url>/<key>?token=…`, built by
  `AshStorage.Token.signed_url/4`. The token covers the key and, when they are
  known, the filename, the content type (the `:content_type` option, else the
  context's `:content_type`, which the URL calculations set to the blob's) and
  a `:disposition` option of `"attachment"`. Mount the plug with the same
  `:secret`.

  ## Options

  - `:root` - (required) the root directory for file storage
  - `:base_url` - (required for `url/2`) the base URL for serving files
  - `:secret` - the secret for signing URLs: a binary, a list of binaries
    (signs with the first, for rotation), or a zero-arity function or
    `{module, function, args}` that returns one and is called on every
    `url/2`. When set, `url/2` returns signed URLs that
    `AshStorage.Plug.DiskServe` verifies. See [Signed URLs](serving.md#signed-urls).
  - `:expires_in` - default expiration for signed URLs in seconds (default: 3600)
  - `:owner_only` - when `true` (the default), files are written with mode
    `0600` and directories are created with mode `0700`. Set it to `false` to
    leave the modes to the umask of the process. Any other value raises
    `ArgumentError`. See "File modes" below.
  - `:chunk_size` - bytes per chunk for `stream_download/2` (default: `65_536`).
    Only `:root` is persisted per `service_opts_fields/0`, so this is honored
    when the context carries live service opts (calling `stream_download/2`
    directly) but not when the context is rebuilt from a blob record via
    `AshStorage.Operations.stream_download/2`, which always uses the default.

  ## File modes

  By default only the operating system user that runs the application can read
  what the service stores. `upload/3` gives every file it writes the mode
  `0600`, also when it replaces a file, and gives the directories it creates,
  including a missing root, the mode `0700`. Directories that already exist
  keep their mode, and so do files that were stored earlier. When a mode cannot
  be set, the upload fails with the error from the file system.

  Set `owner_only: false` when another user has to read the files, for example
  a web server that serves the root itself, and control the modes with the
  umask. On Windows the option has no effect.

  ## Errors

  File-system errors are returned as `AshStorage.Error` exceptions. A read
  of a key that holds no regular file (nothing there, a directory, a path
  below a file) is `AshStorage.Error.NotFound`; `:eacces` and `:eperm` are
  `AshStorage.Error.Denied`; a key that leaves the root, a missing `:root`,
  or an upload to a path that cannot take a file is
  `AshStorage.Error.Invalid`; any other error of the file system, such as
  `:enospc`, is `AshStorage.Error.Unavailable` with the POSIX error as its
  `:reason`. `delete/2` returns `:ok` for a key that holds no file.
  """

  @behaviour AshStorage.Service

  alias AshStorage.Error

  @default_chunk_size 65_536
  @file_mode 0o600
  @directory_mode 0o700

  @impl true
  def service_opts_fields do
    [
      root: [type: :string, allow_nil?: false]
    ]
  end

  @impl true
  def upload(key, io, %AshStorage.Service.Context{} = ctx) do
    owner_only? = owner_only!(ctx.service_opts)

    with {:ok, safe_path} <- path(key, ctx),
         :ok <- ensure_directory(Path.dirname(safe_path), owner_only?),
         :ok <- prepare_file(safe_path, owner_only?),
         :ok <- write_file(safe_path, io) do
      :ok
    else
      {:error, reason} -> {:error, error(:upload, key, reason)}
    end
  end

  defp owner_only!(opts) do
    case Keyword.get(opts, :owner_only, true) do
      value when is_boolean(value) ->
        value

      other ->
        raise ArgumentError,
              "invalid :owner_only option #{inspect(other)}. Expected true or false"
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp write_file(path, io) do
    case io do
      %File.Stream{} = stream ->
        stream
        |> Stream.into(File.stream!(path))
        |> Stream.run()

      data when is_binary(data) or is_list(data) ->
        File.write(path, data)
    end
  end

  # Creates the missing directories one level at a time, so that the mode is
  # set on the directories this call creates and on no others.
  defp ensure_directory(dir, owner_only?) do
    if File.dir?(dir) do
      :ok
    else
      with :ok <- ensure_directory(Path.dirname(dir), owner_only?) do
        make_directory(dir, owner_only?)
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp make_directory(dir, owner_only?) do
    case File.mkdir(dir) do
      :ok when owner_only? -> File.chmod(dir, @directory_mode)
      :ok -> :ok
      # another upload created it first
      {:error, :eexist} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp prepare_file(_path, false), do: :ok

  # The mode is set while the file is still empty (or still holds the old
  # content, when it is being replaced), so the new content is not written
  # under the umask's mode. This narrows the window, it does not close it: a
  # process that opened the file before the `chmod` keeps its handle. Opening
  # for append creates the file without truncating it and fails on a directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp prepare_file(path, true) do
    with {:ok, device} <- File.open(path, [:append]),
         :ok <- File.close(device) do
      File.chmod(path, @file_mode)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def download(key, %AshStorage.Service.Context{} = ctx) do
    with {:ok, safe_path} <- path(key, ctx),
         {:ok, data} <- read_regular_file(safe_path),
         :ok <- verify_md5(data, ctx.expected_md5, key) do
      {:ok, data}
    else
      {:error, %{__exception__: true} = error} -> {:error, error}
      {:error, reason} -> {:error, error(:download, key, reason)}
    end
  end

  # `File.read/1` reads whatever the path opens, so a device or a FIFO under
  # the root would be read too; only a regular file holds a stored file.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_regular_file(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular}} -> File.read(path)
      {:ok, %File.Stat{}} -> {:error, :not_regular}
      {:error, reason} -> {:error, reason}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def stream_download(key, %AshStorage.Service.Context{} = ctx) do
    chunk_size = Keyword.get(ctx.service_opts, :chunk_size, @default_chunk_size)

    with {:ok, path} <- file_path(key, ctx) do
      {:ok, File.stream!(path, chunk_size)}
    end
  end

  # The only place that turns a key into a path that may be read, shared with
  # `AshStorage.Plug.DiskServe` so that the plug serves exactly what the service would read.
  # sobelow_skip ["Traversal.FileModule"]
  @doc false
  @spec file_path(AshStorage.Service.key(), AshStorage.Service.Context.t()) ::
          {:ok, Path.t()} | {:error, AshStorage.Error.t()}
  def file_path(key, %AshStorage.Service.Context{} = ctx) do
    with {:ok, safe_path} <- path(key, ctx),
         {:ok, %File.Stat{type: :regular}} <- File.stat(safe_path) do
      {:ok, safe_path}
    else
      {:ok, %File.Stat{}} -> {:error, error(:stream_download, key, :not_regular)}
      {:error, reason} -> {:error, error(:stream_download, key, reason)}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def delete(key, %AshStorage.Service.Context{} = ctx) do
    with {:ok, safe_path} <- path(key, ctx),
         :ok <- File.rm(safe_path) do
      :ok
    else
      # No file under the key: nothing there, or a path below a file
      {:error, reason} when reason in [:enoent, :enotdir] -> :ok
      {:error, reason} -> {:error, error(:delete, key, reason)}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def exists?(key, %AshStorage.Service.Context{} = ctx) do
    case path(key, ctx) do
      {:ok, safe_path} -> {:ok, File.exists?(safe_path)}
      {:error, reason} -> {:error, error(:exists?, key, reason)}
    end
  end

  # sobelow_skip ["Crypto.WeakHash", "Traversal.FileModule"]
  @impl true
  def head(key, %AshStorage.Service.Context{} = ctx) do
    with {:ok, safe_path} <- path(key, ctx),
         {:ok, data} <- read_regular_file(safe_path) do
      {:ok,
       %{etag: nil, content_md5: Base.encode64(:erlang.md5(data)), byte_size: byte_size(data)}}
    else
      {:error, reason} -> {:error, error(:head, key, reason)}
    end
  end

  @impl true
  def url(key, %AshStorage.Service.Context{} = ctx) do
    opts = ctx.service_opts
    base_url = Keyword.fetch!(opts, :base_url)
    plain_url = "#{base_url}/#{key}"
    filename = present(Keyword.get(opts, :filename)) || present(ctx.filename)

    case Keyword.get(opts, :secret) do
      nil ->
        # A query parameter, not a path segment: a segment after the key could
        # not be told apart from a key that contains `/`.
        if filename,
          do: plain_url <> "?" <> URI.encode_query([{"filename", filename}]),
          else: plain_url

      secret ->
        AshStorage.Token.signed_url(plain_url, secret, key,
          expires_in: Keyword.get(opts, :expires_in),
          disposition: Keyword.get(opts, :disposition),
          filename: filename,
          content_type: present(Keyword.get(opts, :content_type)) || present(ctx.content_type)
        )
    end
  end

  defp present(""), do: nil
  defp present(value), do: value

  @impl true
  def direct_upload(key, %AshStorage.Service.Context{} = ctx) do
    case Keyword.get(ctx.service_opts, :base_url) do
      base_url when is_binary(base_url) ->
        {:ok,
         %{
           url: "#{base_url}/disk/#{key}",
           method: :put,
           headers: %{
             "content-type" =>
               Keyword.get(ctx.service_opts, :content_type, "application/octet-stream")
           }
         }}

      _ ->
        {:error, error(:direct_upload, key, :missing_base_url)}
    end
  end

  defp verify_md5(_data, nil, _key), do: :ok

  # sobelow_skip ["Crypto.WeakHash"]
  defp verify_md5(data, expected, key) do
    case Base.encode64(:erlang.md5(data)) do
      ^expected ->
        :ok

      actual ->
        {:error,
         %Error.ChecksumMismatch{
           operation: :download,
           key: key,
           algorithm: :md5,
           expected: expected,
           actual: actual
         }}
    end
  end

  # The path a key names under the root, or the reason there is none
  defp path(key, %AshStorage.Service.Context{} = ctx) do
    case Keyword.get(ctx.service_opts, :root) do
      root when is_binary(root) and root != "" -> safe_file_path(root, key)
      _ -> {:error, :missing_root}
    end
  end

  defp safe_file_path(root, key) do
    case Path.safe_relative(key, root) do
      {:ok, path} ->
        {:ok, Path.join(root, path)}

      :error ->
        {:error, :invalid_key}
    end
  end

  # How a file-system error reads as an `AshStorage.Error`. On a read, a path
  # that is a directory, that goes below a file, or that is not a regular file
  # holds no file, as a path that does not exist. On an upload such a path
  # cannot take the file, which is the key's fault.
  defp error(operation, key, reason)
       when operation == :upload and reason in [:eisdir, :enotdir] do
    %Error.Invalid{operation: operation, key: key, reason: reason}
  end

  defp error(operation, key, reason)
       when operation != :upload and reason in [:enoent, :enotdir, :eisdir, :not_regular] do
    %Error.NotFound{operation: operation, key: key}
  end

  defp error(operation, key, reason)
       when reason in [:invalid_key, :missing_root, :missing_base_url] do
    %Error.Invalid{operation: operation, key: key, reason: reason}
  end

  defp error(operation, key, reason) when reason in [:eacces, :eperm] do
    %Error.Denied{operation: operation, key: key, reason: reason}
  end

  defp error(operation, key, reason) do
    %Error.Unavailable{operation: operation, key: key, reason: reason}
  end
end
