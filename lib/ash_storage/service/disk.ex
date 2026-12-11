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

  Without a `:secret`, `url/3` returns `<base_url>/<key>`. When a filename is
  known, from the `AshStorage.Service.UrlOptions` (the URL calculations give
  the blob's filename) or else the `:filename` option, it is added as a
  `filename` query parameter, which the plug uses for the download name and
  to guess the content type.

  With a `:secret`, `url/3` returns `<base_url>/<key>?token=…`, built by
  `AshStorage.Token.signed_url/4`. The token covers the key and, when they are
  known, the filename, the content type and a disposition of `:attachment`,
  each from the URL options or else the option of the same name. Mount the
  plug with the same `:secret`.

  ## Options

  - `:root` - (required) the root directory for file storage
  - `:base_url` - (required for `url/3`) the base URL for serving files
  - `:secret` - the secret for signing URLs: a binary, a list of binaries
    (signs with the first, for rotation), or a zero-arity function or
    `{module, function, args}` that returns one and is called on every
    `url/3`. When set, `url/3` returns signed URLs that
    `AshStorage.Plug.DiskServe` verifies. See [Signed URLs](serving.md#signed-urls).
  - `:expires_in` - default expiration for signed URLs in seconds (default: 3600)
  - `:owner_only` - when `true` (the default), files are written with mode
    `0600` and directories are created with mode `0700`. Set it to `false` to
    leave the modes to the umask of the process. Any other value raises
    `ArgumentError`. See "File modes" below.
  - `:chunk_size` - bytes per chunk that `stream/3` reads (default: `65_536`).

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

  An upload is written to a file beside the key, `<key>.upload-<random>`,
  and renamed over the key once its bytes match the source; the file is
  removed when the upload fails or raises. A process killed in the middle
  of an upload can leave it behind.

  ## Errors

  File-system errors are returned as `AshStorage.Error` exceptions. A read
  of a key that holds no regular file (nothing there, a directory, a path
  below a file) is `AshStorage.Error.NotFound`; `:eacces` and `:eperm` are
  `AshStorage.Error.Denied`; a key that leaves the root, a missing `:root`,
  or an upload to a path that cannot take a file is
  `AshStorage.Error.Invalid`; any other error of the file system, such as
  `:enospc`, is `AshStorage.Error.Unavailable` with the POSIX error as its
  `:reason`. `delete/2` returns `:ok` for a key that holds no file.

  ## Capabilities

  `:logical_checksum`, `:range` and `:serve_by_key`. Disk takes no direct
  uploads: no plug receives
  them, so `AshStorage.Operations.prepare_direct_upload/3` returns
  `AshStorage.Error.Unsupported` for an attachment on Disk.

  `:url` with a `:base_url`. `:url_disposition` with a `:base_url` and a
  `:secret`: only the token can carry the disposition and the content type
  to `AshStorage.Plug.DiskServe`. An unsigned URL carries the filename alone,
  and the `:inline` option of the plug decides there.
  """

  use AshStorage.Service

  alias AshStorage.Error

  @default_chunk_size 65_536
  @file_mode 0o600
  @directory_mode 0o700

  @impl true
  def capabilities(%AshStorage.Service.Context{service_opts: opts}) do
    url =
      cond do
        is_nil(Keyword.get(opts, :base_url)) -> []
        is_nil(Keyword.get(opts, :secret)) -> [:url]
        true -> [:url, :url_disposition]
      end

    [:logical_checksum, :range, :serve_by_key] ++ url
  end

  @impl true
  # sobelow_skip ["Traversal.FileModule"]
  def upload(key, %AshStorage.Service.Source{} = source, %AshStorage.Service.Context{} = ctx) do
    owner_only? = owner_only!(ctx.service_opts)

    with {:ok, safe_path} <- path(key, ctx),
         :ok <- ensure_directory(Path.dirname(safe_path), owner_only?) do
      # Written beside the file and renamed over it when what was written
      # matches the source, so a mismatch leaves the key as it was
      temp_path = safe_path <> ".upload-" <> Base.url_encode64(:crypto.strong_rand_bytes(9))

      result =
        try do
          write_checked(temp_path, safe_path, source, owner_only?)
        after
          # gone after the rename; there after a mismatch, an error or a raise
          _ = File.rm(temp_path)
        end

      case result do
        :ok -> {:ok, %{}}
        {:error, error} -> {:error, upload_error(ctx, key, source, error)}
      end
    else
      {:error, reason} -> {:error, error(ctx, :upload, key, reason)}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp write_checked(temp_path, path, source, owner_only?) do
    {:sha256, expected} = source.checksum

    with :ok <- prepare_file(temp_path, owner_only?),
         {:ok, ^expected} <- write_file(temp_path, source) do
      File.rename(temp_path, path)
    else
      {:ok, actual} -> {:error, {:mismatch, actual}}
      {:error, _reason} = error -> error
    end
  end

  defp upload_error(ctx, key, source, {:mismatch, actual}) do
    {:sha256, expected} = source.checksum

    %Error.ChecksumMismatch{
      service: ctx.service,
      operation: :upload,
      key: key,
      algorithm: :sha256,
      expected: expected,
      actual: actual
    }
  end

  defp upload_error(ctx, key, _source, reason), do: error(ctx, :upload, key, reason)

  defp owner_only!(opts) do
    case Keyword.get(opts, :owner_only, true) do
      value when is_boolean(value) ->
        value

      other ->
        raise ArgumentError,
              "invalid :owner_only option #{inspect(other)}. Expected true or false"
    end
  end

  # Writes the source and returns the SHA-256 of what was written
  # sobelow_skip ["Traversal.FileModule"]
  defp write_file(path, source) do
    with {:ok, device} <- File.open(path, [:write, :binary]) do
      try do
        source
        |> AshStorage.Service.Source.stream()
        |> Enum.reduce_while({:ok, :crypto.hash_init(:sha256)}, fn chunk, {:ok, hash} ->
          case :file.write(device, chunk) do
            :ok -> {:cont, {:ok, :crypto.hash_update(hash, chunk)}}
            {:error, _} = error -> {:halt, error}
          end
        end)
        |> case do
          {:ok, hash} -> {:ok, hash |> :crypto.hash_final() |> Base.encode64()}
          error -> error
        end
      after
        File.close(device)
      end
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
  # The file is opened once here, so that a file that cannot be read is an
  # error before the first byte, and again as the stream is consumed
  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def stream(key, %AshStorage.Service.Context{} = ctx, opts) do
    chunk_size = Keyword.get(ctx.service_opts, :chunk_size, @default_chunk_size)
    {first, count} = range(Keyword.get(opts, :range))

    with {:ok, path} <- file_path(key, ctx),
         {:ok, device} <- open(path, ctx, key) do
      File.close(device)
      {:ok, read_stream(path, first, count, chunk_size, ctx, key)}
    end
  end

  defp range(nil), do: {0, :all}
  defp range({first, nil}), do: {first, :all}
  defp range({first, last}) when last >= first, do: {first, last - first + 1}
  defp range({first, _last}), do: {first, 0}

  # sobelow_skip ["Traversal.FileModule"]
  defp open(path, ctx, key) do
    case File.open(path, [:read, :binary]) do
      {:ok, device} -> {:ok, device}
      {:error, reason} -> {:error, error(ctx, :stream, key, reason)}
    end
  end

  defp read_stream(path, first, count, chunk_size, ctx, key) do
    Stream.resource(
      fn ->
        {:ok, device} = with {:error, error} <- open(path, ctx, key), do: raise(error)
        {:ok, _} = :file.position(device, first)
        {device, count}
      end,
      fn
        {device, 0} ->
          {:halt, {device, 0}}

        {device, remaining} ->
          size = if remaining == :all, do: chunk_size, else: min(chunk_size, remaining)

          case IO.binread(device, size) do
            :eof -> {:halt, {device, remaining}}
            {:error, reason} -> raise error(ctx, :stream, key, reason)
            data -> {[data], {device, left(remaining, byte_size(data))}}
          end
      end,
      fn {device, _} -> File.close(device) end
    )
  end

  defp left(:all, _read), do: :all
  defp left(remaining, read), do: remaining - read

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
      {:ok, %File.Stat{}} -> {:error, error(ctx, :stream, key, :not_regular)}
      {:error, reason} -> {:error, error(ctx, :stream, key, reason)}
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
      {:error, reason} -> {:error, error(ctx, :delete, key, reason)}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def head(key, %AshStorage.Service.Context{} = ctx) do
    with {:ok, safe_path} <- path(key, ctx),
         {:ok, data} <- read_regular_file(safe_path) do
      {:ok,
       %{
         byte_size: byte_size(data),
         checksum: {:sha256, Base.encode64(:crypto.hash(:sha256, data))},
         content_type: nil
       }}
    else
      {:error, reason} -> {:error, error(ctx, :head, key, reason)}
    end
  end

  @impl true
  def url(key, %AshStorage.Service.Context{} = ctx, %AshStorage.Service.UrlOptions{} = options) do
    opts = ctx.service_opts

    case Keyword.get(opts, :base_url) do
      nil -> {:error, error(ctx, :url, key, :missing_base_url)}
      base_url -> {:ok, url(key, "#{base_url}/#{key}", opts, options)}
    end
  end

  # A value of the URL options wins over the option of the same name
  defp url(key, plain_url, opts, options) do
    filename = present(options.filename) || present(Keyword.get(opts, :filename))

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
          disposition: options.disposition || Keyword.get(opts, :disposition),
          filename: filename,
          content_type: present(options.content_type) || present(Keyword.get(opts, :content_type))
        )
    end
  end

  defp present(""), do: nil
  defp present(value), do: value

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
  defp error(ctx, operation, key, reason)
       when operation == :upload and reason in [:eisdir, :enotdir] do
    %Error.Invalid{service: ctx.service, operation: operation, key: key, reason: reason}
  end

  defp error(ctx, operation, key, reason)
       when operation != :upload and reason in [:enoent, :enotdir, :eisdir, :not_regular] do
    %Error.NotFound{service: ctx.service, operation: operation, key: key}
  end

  defp error(ctx, operation, key, reason)
       when reason in [:invalid_key, :missing_root, :missing_base_url] do
    %Error.Invalid{service: ctx.service, operation: operation, key: key, reason: reason}
  end

  defp error(ctx, operation, key, reason) when reason in [:eacces, :eperm] do
    %Error.Denied{service: ctx.service, operation: operation, key: key, reason: reason}
  end

  defp error(ctx, operation, key, reason) do
    %Error.Unavailable{service: ctx.service, operation: operation, key: key, reason: reason}
  end
end
