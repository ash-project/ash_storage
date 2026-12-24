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

  Without a `:url_secret`, `url/3` returns `<base_url>/<key>`. The key
  of a new file ends in the extension of its content type, which the plug
  goes by. For a key without a known extension, such as that of a file stored
  before keys had one, the filename is added as a `filename` query parameter
  when it is known, from the `AshStorage.Service.UrlOptions` (the URL
  calculations give the blob's filename) or else the `:filename` option; the
  plug guesses the content type from it and names the download after it.

  With a `:url_secret`, `url/3` returns `<base_url>/<key>?token=…`. The token
  covers the key, its expiry and, when they are
  known, the filename, the content type and a disposition of `:attachment`,
  each from the URL options or else the option of the same name. Mount the
  plug with the same value as its `:secret`.

  ## Options

  - `:root` - (required) the root directory for file storage
  - `:base_url` - (required for `url/3`) the base URL for serving files
  - `:url_secret` - the secret for signing URLs: a binary, a list of binaries
    (signs with the first, for rotation), or a zero-arity function or
    `{module, function, args}` that returns one and is called on every
    `url/3`. When set, `url/3` returns signed URLs that
    `AshStorage.Plug.DiskServe` verifies. See [Signed URLs](serving.md#signed-urls).
  - `:expires_in` - default expiration for signed URLs in seconds (default: 3600).
    The `expires_in` of the `AshStorage.Service.UrlOptions` shortens it, and
    never lengthens it. A URL without `:url_secret` does not expire.
  - `:owner_only` - when `true` (the default), files are written with mode
    `0600` and directories are created with mode `0700`. Set it to `false` to
    leave the modes to the umask of the process. Any other value raises
    `ArgumentError`. See "File modes" below.
  - `:chunk_size` - bytes per chunk that `stream/3` reads (default: `65_536`).
  - `:upload_url` - the URL `AshStorage.Plug.DiskUpload` is mounted at.
    With it and an `:upload_secret`, the service takes direct uploads; see
    "Direct uploads" below.
  - `:upload_secret` - the secret for signing the targets of direct uploads,
    in the forms of `:url_secret`. The two are separate, so a service can
    take direct uploads and give unsigned URLs; they may be the same value.

  ## One root for each service

  Two services on one root would share their files: a key is unique per
  name, so a purge of one service's blob could remove the other's file.
  `validate_options/2` reports a Disk service whose root is the root of
  another Disk service of the blob resource, or lies inside it, when the
  resource compiles and in `AshStorage.Services.validate!/1`. It compares
  the paths as `Path.expand/1` gives them and does not look at the file
  system, so it does not notice a symbolic link to the same directory. It
  does not compare a service with `:tenant_opts`, whose root can depend on
  the tenant, nor the services of another blob resource.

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

  ## Direct uploads

  With `:upload_url` and `:upload_secret`, a client can upload a file to the
  application, which writes it as `upload/3` does, through
  `AshStorage.Plug.DiskUpload` mounted at `:upload_url`:

      # the blob resource
      services do
        service :local,
                {AshStorage.Service.Disk,
                 root: "priv/storage",
                 base_url: "/storage/files",
                 upload_url: "/storage/uploads",
                 upload_secret: {MyApp.Secrets, :uploads, []}}
      end

      # the router
      forward "/storage/uploads", AshStorage.Plug.DiskUpload,
        blob_resource: MyApp.Storage.Blob,
        service: :local

  `direct_upload/3` returns a `PUT` target at `<upload_url>/<key>?token=…`,
  with the key's segments percent-encoded, the header `content-type:
  application/octet-stream`, and a token for the upload, signed with the
  `:upload_secret`, that names the key, the declared size and a
  declared SHA-256. The plug takes one body of that size, and of that
  SHA-256 when one was declared, for a key that holds no file. A declared
  MD5 is not taken: `head/2` reports a SHA-256, so an MD5 could not be
  compared when the upload is attached. The URLs of `url/3` are signed only
  with a `:url_secret`. See [Direct uploads](direct-uploads.md#disk).

  ## Capabilities

  `:logical_checksum` and `:range`. `:direct_upload` with
  an `:upload_url` and an `:upload_secret`; without them
  `AshStorage.Operations.prepare_direct_upload/3` returns
  `AshStorage.Error.Unsupported` for an attachment on Disk.

  `:url` with a `:base_url`. `:url_disposition` with a `:base_url` and a
  `:url_secret`: only the token can carry the disposition and the content type
  to `AshStorage.Plug.DiskServe`. An unsigned URL carries the filename at
  most, and the `:inline` option of the plug decides there.
  """

  use AshStorage.Service

  alias AshStorage.Error

  @default_chunk_size 65_536
  @default_upload_expires_in 900

  # The lifetime of a signed URL without `:expires_in`
  @default_url_expires_in 3600
  @file_mode 0o600
  @directory_mode 0o700

  @impl true
  def capabilities(%AshStorage.Service.Context{service_opts: opts} = ctx) do
    refuse_secret!(ctx)

    url =
      cond do
        is_nil(Keyword.get(opts, :base_url)) -> []
        is_nil(Keyword.get(opts, :url_secret)) -> [:url]
        true -> [:url, :url_disposition]
      end

    direct_upload =
      if is_nil(Keyword.get(opts, :upload_url)) or is_nil(Keyword.get(opts, :upload_secret)),
        do: [],
        else: [:direct_upload]

    direct_upload ++ [:logical_checksum, :range] ++ url
  end

  # `:secret` signed both URLs and upload targets, and is refused rather than
  # ignored: a service that no longer signed would give lasting URLs to files
  # that were private. An application that does not call
  # `AshStorage.Services.validate!/1` gets the same text at the first use.
  defp refuse_secret!(%AshStorage.Service.Context{service_opts: opts, service: name}) do
    if Keyword.has_key?(opts, :secret) do
      who = if name, do: "the service #{inspect(name)}", else: "a service"
      raise ArgumentError, "#{who} #{AshStorage.Removed.disk_secret()}"
    end
  end

  # One of two services on the same root reports it, the one whose name
  # comes later, and of two nested roots the inner one. The messages do not
  # show the roots, which are option values.
  @impl true
  def validate_options(
        %AshStorage.Service.Context{service: name, service_opts: opts},
        definitions
      ) do
    secret = if Keyword.has_key?(opts, :secret), do: [AshStorage.Removed.disk_secret()], else: []

    case secret ++ root_problems(name, definitions) do
      [] -> :ok
      problems -> {:error, problems}
    end
  end

  defp root_problems(name, definitions) do
    case fixed_root(definitions[name]) do
      {:ok, root} ->
        for {other, definition} <- definitions,
            other != name,
            {:ok, other_root} <- [fixed_root(definition)],
            problem = shared_root_problem(name, root, other, other_root),
            do: problem

      :error ->
        []
    end
  end

  defp shared_root_problem(name, root, other, root) do
    if name > other do
      "has the same `:root` as #{inspect(other)}: two services on one root can remove " <>
        "each other's files. Give each a separate directory"
    end
  end

  defp shared_root_problem(_name, root, other, other_root) do
    if List.starts_with?(root, other_root) do
      "has a `:root` inside the one of #{inspect(other)}: two services on one root can " <>
        "remove each other's files. Give each a separate directory"
    end
  end

  # The segments of a Disk service's root, where it does not depend on the
  # tenant
  defp fixed_root({__MODULE__, opts}) do
    root = Keyword.get(opts, :root)

    if is_binary(root) and not Keyword.has_key?(opts, :tenant_opts),
      do: {:ok, root |> Path.expand() |> Path.split()},
      else: :error
  end

  defp fixed_root(_definition), do: :error

  @doc """
  The target of a direct upload of `key`, for `AshStorage.Plug.DiskUpload`
  mounted at the `:upload_url`: a `PUT` of `application/octet-stream` to
  `<upload_url>/<key>?token=…`, valid for the request's `:expires_in`
  seconds. The token names the key, the declared size and a declared
  SHA-256, and the target's `:checksum_algorithm` is then `:sha256`. A
  declared MD5 is not named, and the target's `:checksum_algorithm` is
  `nil`. A request without a size is `AshStorage.Error.Invalid`; a service
  without `:upload_url` or `:upload_secret` returns
  `AshStorage.Error.Unsupported`.
  """
  @impl true
  def direct_upload(
        key,
        %AshStorage.Service.Context{} = ctx,
        %AshStorage.DirectUpload.Request{} = request
      ) do
    refuse_secret!(ctx)

    with {:ok, upload_url, secret} <- upload_options(ctx, key),
         :ok <- declared_size(ctx, key, request.byte_size),
         {:ok, _path} <- direct_upload_path(ctx, key) do
      expires_in = request.expires_in || @default_upload_expires_in
      issued_at = System.system_time(:second)
      sha256 = declared_sha256(request.checksum)

      token =
        AshStorage.Token.sign(
          %{"s" => key, "z" => request.byte_size, "c" => sha256},
          secret,
          purpose: :upload,
          expires_in: expires_in,
          issued_at: issued_at
        )

      {:ok,
       %AshStorage.DirectUpload.Target{
         url: "#{upload_url}/#{encode_key(key)}?token=#{token}",
         method: :put,
         headers: %{"content-type" => "application/octet-stream"},
         expires_at: DateTime.from_unix!(issued_at + expires_in),
         checksum_algorithm: if(sha256, do: :sha256)
       }}
    end
  end

  defp upload_options(ctx, key) do
    case {ctx.service_opts[:upload_url], ctx.service_opts[:upload_secret]} do
      {upload_url, secret} when is_binary(upload_url) and not is_nil(secret) ->
        {:ok, String.trim_trailing(upload_url, "/"), secret}

      _ ->
        {:error,
         %Error.Unsupported{
           service: ctx.service,
           operation: :direct_upload,
           key: key,
           capability: :direct_upload
         }}
    end
  end

  defp declared_size(_ctx, _key, size) when is_integer(size) and size >= 0, do: :ok

  defp declared_size(ctx, key, _size),
    do:
      {:error,
       %Error.Invalid{
         service: ctx.service,
         operation: :direct_upload,
         key: key,
         reason: :byte_size_required
       }}

  defp direct_upload_path(ctx, key) do
    case path(key, ctx) do
      {:ok, path} -> {:ok, path}
      {:error, reason} -> {:error, error(ctx, :direct_upload, key, reason)}
    end
  end

  defp declared_sha256({:sha256, sha256}), do: sha256
  defp declared_sha256(_checksum), do: nil

  # Each segment of the key percent-encoded, as `AshStorage.Plug.DiskUpload`
  # decodes it
  defp encode_key(key) do
    key
    |> String.split("/")
    |> Enum.map_join("/", fn segment -> URI.encode(segment, &URI.char_unreserved?/1) end)
  end

  @impl true
  def upload(key, %AshStorage.Service.Source{} = source, %AshStorage.Service.Context{} = ctx) do
    {:sha256, expected} = source.checksum

    write_chunks = fn file, write ->
      source
      |> AshStorage.Service.Source.stream()
      |> Enum.reduce_while({:ok, file, nil}, fn chunk, {:ok, file, nil} ->
        case write.(file, chunk) do
          {:ok, file} -> {:cont, {:ok, file, nil}}
          {:error, reason} -> {:halt, {:error, reason, nil}}
        end
      end)
    end

    accept = fn _byte_size, sha256 ->
      if sha256 == expected, do: :ok, else: {:error, {:mismatch, sha256}}
    end

    case write(key, ctx, write_chunks, accept) do
      {:ok, _written, nil} -> {:ok, %{}}
      {:error, reason, nil} -> {:error, upload_error(ctx, key, source, reason)}
    end
  end

  @doc false
  # Writes a file under `key` from the chunks `write_chunks` writes, the
  # only place that does, shared with `AshStorage.Plug.DiskUpload` so that a
  # direct upload is written where and as `upload/3` writes. `write_chunks`
  # is given the open file and a function that writes one chunk to it,
  # `write.(file, chunk)`, which returns `{:ok, file}` with the file to write
  # the next chunk to, or `{:error, reason}`. It returns
  # `{:ok, file, acc}` once it has written them all, or
  # `{:error, reason, acc}`; `acc` is handed back. The file is written
  # beside the key, `<key>.upload-<random>`, and renamed over it when
  # `accept` returns `:ok` for the size and the SHA-256 of what was written,
  # so a failure leaves the key as it was; the file beside it is removed
  # after a failure, an error or a raise. With `replace: false` a file the
  # key holds is not replaced: the file is linked to the key, and a key that
  # holds one by then is `{:error, :eexist, acc}`. Returns
  # `{:ok, %{byte_size: size, sha256: base64}, acc}` or
  # `{:error, reason, acc}`, with a reason of the file system, of
  # `write_chunks` or of `accept`.
  @spec write(
          AshStorage.Service.key(),
          AshStorage.Service.Context.t(),
          (file, (file, binary() -> {:ok, file} | {:error, term()}) ->
             {:ok, file, acc} | {:error, term(), acc}),
          (non_neg_integer(), String.t() -> :ok | {:error, term()}),
          keyword()
        ) ::
          {:ok, %{byte_size: non_neg_integer(), sha256: String.t()}, acc}
          | {:error, term(), acc}
        when acc: term(), file: term()
  # sobelow_skip ["Traversal.FileModule"]
  def write(key, %AshStorage.Service.Context{} = ctx, write_chunks, accept, opts \\ []) do
    owner_only? = owner_only!(ctx.service_opts)
    replace? = Keyword.get(opts, :replace, true)

    with {:ok, safe_path} <- path(key, ctx),
         :ok <- ensure_directory(Path.dirname(safe_path), owner_only?) do
      temp_path = safe_path <> ".upload-" <> Base.url_encode64(:crypto.strong_rand_bytes(9))

      try do
        with {:ok, written, acc} <- write_temp(temp_path, owner_only?, write_chunks) do
          case accept.(written.byte_size, written.sha256) do
            :ok ->
              case put_in_place(temp_path, safe_path, replace?) do
                :ok -> {:ok, written, acc}
                {:error, reason} -> {:error, reason, acc}
              end

            {:error, reason} ->
              {:error, reason, acc}
          end
        end
      after
        # gone after the rename; there after a refusal, an error or a raise
        _ = File.rm(temp_path)
      end
    else
      {:error, reason} -> {:error, reason, nil}
    end
  end

  defp put_in_place(temp_path, path, true), do: File.rename(temp_path, path)
  # a hard link fails when the key holds a file; the file beside it is removed after
  # sobelow_skip ["Traversal.FileModule"]
  defp put_in_place(temp_path, path, false), do: File.ln(temp_path, path)

  defp write_temp(temp_path, owner_only?, write_chunks) do
    case prepare_file(temp_path, owner_only?) do
      :ok -> write_file(temp_path, write_chunks)
      {:error, reason} -> {:error, reason, nil}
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

  # Writes what `write_chunks` writes, and returns the size and the SHA-256
  # of what was written
  # sobelow_skip ["Traversal.FileModule"]
  defp write_file(path, write_chunks) do
    case File.open(path, [:write, :binary]) do
      {:ok, device} ->
        try do
          case write_chunks.({device, 0, :crypto.hash_init(:sha256)}, &write_chunk/2) do
            {:ok, {_device, size, hash}, acc} ->
              {:ok, %{byte_size: size, sha256: hash |> :crypto.hash_final() |> Base.encode64()},
               acc}

            {:error, _reason, _acc} = error ->
              error
          end
        after
          File.close(device)
        end

      {:error, reason} ->
        {:error, reason, nil}
    end
  end

  defp write_chunk({device, size, hash}, chunk) do
    case :file.write(device, chunk) do
      :ok -> {:ok, {device, size + IO.iodata_length(chunk), :crypto.hash_update(hash, chunk)}}
      {:error, _reason} = error -> error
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

    with {:ok, path, _stat} <- file_path(key, ctx),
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

  # The size and the SHA-256 of a stored file, read a chunk at a time.
  # Opening a path reads whatever it names, so a device or a FIFO under the
  # root would be read too; only a regular file holds a stored file.
  # sobelow_skip ["Traversal.FileModule"]
  defp digest_regular_file(path) do
    with {:ok, %File.Stat{type: :regular}} <- File.stat(path),
         {:ok, device} <- File.open(path, [:read, :binary]) do
      try do
        digest(device, 0, :crypto.hash_init(:sha256))
      after
        File.close(device)
      end
    else
      {:ok, %File.Stat{}} -> {:error, :not_regular}
      {:error, reason} -> {:error, reason}
    end
  end

  # The size is counted with the hash, so that the two are of the same bytes
  # when the file is replaced meanwhile
  defp digest(device, size, hash) do
    case IO.binread(device, @default_chunk_size) do
      :eof ->
        {:ok, size, hash |> :crypto.hash_final() |> Base.encode64()}

      {:error, reason} ->
        {:error, reason}

      chunk ->
        digest(device, size + byte_size(chunk), :crypto.hash_update(hash, chunk))
    end
  end

  # The only place that turns a key into a path that may be read, shared with
  # `AshStorage.Plug.DiskServe` so that the plug serves exactly what the service would read.
  # The stat, with its times in Unix seconds, is what the plug's validators come from.
  # sobelow_skip ["Traversal.FileModule"]
  @doc false
  @spec file_path(AshStorage.Service.key(), AshStorage.Service.Context.t()) ::
          {:ok, Path.t(), File.Stat.t()} | {:error, AshStorage.Error.t()}
  def file_path(key, %AshStorage.Service.Context{} = ctx) do
    with {:ok, safe_path} <- path(key, ctx),
         {:ok, %File.Stat{type: :regular} = stat} <- File.stat(safe_path, time: :posix) do
      {:ok, safe_path, stat}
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
         {:ok, byte_size, sha256} <- digest_regular_file(safe_path) do
      {:ok, %{byte_size: byte_size, checksum: {:sha256, sha256}, content_type: nil}}
    else
      {:error, reason} -> {:error, error(ctx, :head, key, reason)}
    end
  end

  @impl true
  def url(key, %AshStorage.Service.Context{} = ctx, %AshStorage.Service.UrlOptions{} = options) do
    refuse_secret!(ctx)
    opts = ctx.service_opts

    case Keyword.get(opts, :base_url) do
      nil -> {:error, error(ctx, :url, key, :missing_base_url)}
      base_url -> {:ok, url(key, "#{base_url}/#{key}", opts, options)}
    end
  end

  # A value of the URL options wins over the option of the same name
  defp url(key, plain_url, opts, options) do
    filename = present(options.filename) || present(Keyword.get(opts, :filename))

    case Keyword.get(opts, :url_secret) do
      nil ->
        # A query parameter, not a path segment: a segment after the key could
        # not be told apart from a key that contains `/`. A key that tells
        # its type gets none, so that a cache sees one URL for the file.
        if filename && is_nil(AshStorage.Plug.ResponseMetadata.path_type(key)),
          do: plain_url <> "?" <> URI.encode_query([{"filename", filename}]),
          else: plain_url

      secret ->
        AshStorage.Token.signed_url(plain_url, secret, key,
          expires_in:
            AshStorage.Service.UrlOptions.lifetime(
              options,
              Keyword.get(opts, :expires_in, @default_url_expires_in)
            ),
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
