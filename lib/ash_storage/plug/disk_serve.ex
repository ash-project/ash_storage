if Code.ensure_loaded?(Plug.Conn) do
  defmodule AshStorage.Plug.DiskServe do
    @moduledoc """
    A Plug for serving files stored by `AshStorage.Service.Disk`.

    Uses `Plug.Conn.send_file/5` for efficient file serving (sendfile on supported platforms).

    ## Usage

    In your router:

        forward "/files", AshStorage.Plug.DiskServe,
          root: "priv/storage"

    With signed URL verification, and images allowed to render in the browser:

        forward "/files", AshStorage.Plug.DiskServe,
          root: "priv/storage",
          secret: "a-long-secret-key",
          inline: :images

    ## Options

    - `:root` - (required) the root directory where files are stored
    - `:secret` - the secret for verifying signed URLs: a binary, a list of
      binaries (for rotation), or a zero-arity function or `{module, function, args}`
      that returns one. When set, a request without a valid `token` parameter for
      its key gets `403`. See [Signed URLs](serving.md#signed-urls).
    - `:max_lifetime_seconds` - the longest lifetime a signed URL may have been
      issued with, a positive integer. A URL issued for longer gets `403`, however
      much time it has left. Requires `:secret`. See
      [Limiting lifetime](serving.md#limiting-lifetime).
    - `:inline` - content types that may render in the browser: `:none` (default),
      `:images`, `:documents`, or a list such as `["image/png", "application/pdf"]`.
      Every other type is sent as a download.
    - `:content_type_fallback` - Content-Type used when the path gives none
      (default: `"application/octet-stream"`)
    - `:cache_control` - the `Cache-Control` of a file, a header value. The
      default is `"public"` without a `:secret`, so that a browser and a shared
      cache such as a CDN may keep the file, and `"private, no-cache"` with one,
      so that a shared cache does not keep what a signed URL returned and a
      browser asks again with the `ETag`. See "Caching" below.

    `init/1` raises `ArgumentError` for an option it does not know, for an
    option given more than once, for a `:cache_control` that is not a header
    value, and for a mount without `:root` or with a
    `:root` that is not a non-empty string, so that a misspelt option, such as `secrets:` for
    `secret:`, does not leave the mount serving without a signature.

    ## Response headers

    Every response carries `X-Content-Type-Options: nosniff`, and only `GET` and
    `HEAD` are answered (`405` otherwise). A file is sent with
    `Content-Disposition: attachment` unless its content type is in `:inline`.
    A `HEAD` reads no file, wherever the mount is: the server sends the file,
    and leaves it out for a `HEAD`, also when `Plug.Head` in front of the
    mount has made the request a `GET`. That is not so for
    `AshStorage.Plug.Blobs`, which goes in front of `Plug.Head`.

    A type that starts with `text/` is sent with `charset=utf-8`, any other
    without a charset.

    On a signed mount the token decides: it may force a download and set the
    download name, and the `disposition` and `filename` query parameters are
    ignored. On an unsigned mount `?disposition=attachment` forces a download and
    `?filename=` sets the download name. Neither can make a file render inline.

    ## Conditional and range requests

    A file is sent with an `ETag`, made from the time it was written and its
    size, and a `Last-Modified`. An `If-None-Match` that matches the `ETag`, or
    is `*`, gets `304`, and so does, in a request without one, an
    `If-Modified-Since` that is not before the file's time. One range on a
    `GET`, `bytes=first-last`, `bytes=first-` or `bytes=-length`, gets `206`
    with `Content-Range`, and one that starts past the end gets `416` with
    `Content-Range: bytes */<size>`. Several ranges, a range of another form,
    and any range of an empty file get the whole file with `200`. An `If-Range`
    is compared with the `ETag`: when it does not match, or is a date, the
    whole file is sent. `If-Match` and `If-Unmodified-Since` are not weighed.

    On a signed mount the token is checked first: a request without a valid one
    gets `403`, whatever it has cached.

    ## Caching

    `:cache_control` is sent with `200`, `206` and `304`, and never with an
    error, so that no cache is told to keep a `404`. `"public"` names no
    lifetime: a cache keeps the file for as long as it finds fit, and asks again
    with the `ETag`. Files under a generated key never change, so an unsigned
    mount of such files can let caches keep them for good:

        forward "/files", AshStorage.Plug.DiskServe,
          root: "priv/storage",
          cache_control: "public, max-age=31536000, immutable"

    A cache that keeps a file goes on serving it after the file is purged.
    An unsigned mount that only some requests may reach, because a plug in
    front of it checks them, needs `cache_control: "private, no-cache"`.

    ## Keys

    The whole request path below the mount is the storage key, so
    `/files/tenant-1/abc123` serves the key `tenant-1/abc123`. A key that is
    empty, contains a control character, starts with `/` or `\\`, or has a `..`
    segment gets `404` before the signature is checked. The file is then resolved
    by `AshStorage.Service.Disk` with the rules it uses for every other
    operation: a key that names a directory, a path below a file, or a symbolic
    link that leads outside `:root` or has an absolute target gets `404`. See
    [Storage keys](storage-keys.md).

    ## Content type

    On a signed mount the content type comes from the token's content type, else
    from the extension of the token's filename, else from the key. The Disk
    service signs the blob's recorded content type and filename, so `:inline`
    also works for generated keys.

    On an unsigned mount it comes from the extension of the key, which new
    files get from their content type. Only for a key without a known
    extension, such as that of a file stored before keys had one, does it come
    from the extension of `?filename=`. That parameter is chosen by whoever
    makes the request, so listing an active type such as `text/html` or
    `image/svg+xml` in `:inline` on an unsigned mount lets a requester render
    such a file as that type. See [Serving files](serving.md).
    """

    @behaviour Plug

    alias AshStorage.Plug.Conditional
    alias AshStorage.Plug.ResponseMetadata
    alias AshStorage.Plug.SignedRequest
    alias AshStorage.Service.Context
    alias AshStorage.Service.Disk

    @options [
      :root,
      :secret,
      :max_lifetime_seconds,
      :inline,
      :content_type_fallback,
      :cache_control
    ]

    @impl true
    def init(opts) do
      keys = Keyword.keys(opts)

      case keys -- Enum.uniq(keys) do
        [] ->
          :ok

        repeated ->
          raise ArgumentError,
                "#{inspect(__MODULE__)}: options given more than once: " <>
                  inspect(Enum.uniq(repeated))
      end

      case Enum.uniq(keys) -- @options do
        [] ->
          :ok

        unknown ->
          raise ArgumentError,
                "#{inspect(__MODULE__)}: unknown options #{inspect(unknown)}. " <>
                  "Expected: #{inspect(@options)}"
      end

      root =
        case Keyword.fetch(opts, :root) do
          {:ok, root} when is_binary(root) and root != "" ->
            root

          {:ok, other} when other not in [nil, ""] ->
            raise ArgumentError,
                  "#{inspect(__MODULE__)}: `:root` must be a non-empty string, the directory " <>
                    "the files are in, got: #{inspect(other)}"

          _ ->
            raise ArgumentError,
                  "#{inspect(__MODULE__)}: `:root` is required, the directory the files are in"
        end

      signed = SignedRequest.init(opts)

      opts
      |> ResponseMetadata.init()
      |> Map.merge(signed)
      |> Map.put(:root, root)
      |> Map.put(:cache_control, cache_control!(Keyword.fetch(opts, :cache_control), signed))
    end

    defp cache_control!(:error, %{secret: nil}), do: "public"
    defp cache_control!(:error, _signed), do: "private, no-cache"

    defp cache_control!({:ok, value}, _signed) do
      if ResponseMetadata.header_value?(value) do
        value
      else
        raise ArgumentError,
              "#{inspect(__MODULE__)}: invalid :cache_control option #{inspect(value)}. " <>
                ~s(Expected a header value such as "public, max-age=3600")
      end
    end

    @impl true
    def call(conn, opts) do
      conn = ResponseMetadata.put_nosniff(conn)

      if ResponseMetadata.allowed_method?(conn),
        do: serve(conn, opts),
        else: ResponseMetadata.method_not_allowed(conn)
    end

    defp serve(conn, opts) do
      key = Enum.join(conn.path_info, "/")

      with :ok <- AshStorage.Key.validate_lookup(key),
           {:ok, access} <- signed_request(conn, key, opts),
           {:ok, path, stat} <- Disk.file_path(key, Context.new(root: opts.root)) do
        request = ResponseMetadata.request_params(conn, access)

        content_type =
          ResponseMetadata.content_type([
            {if(access == :unsigned, do: :requested_filename, else: :filename), request.filename},
            declared: request.content_type,
            key: key,
            fallback: opts.content_type_fallback
          ])

        headers =
          &ResponseMetadata.put_file_headers(
            &1,
            content_type,
            opts.inline,
            request,
            charset(content_type)
          )

        respond(conn, path, stat, headers, opts.cache_control)
      else
        {:error, :forbidden} ->
          conn |> Plug.Conn.send_resp(403, "Forbidden") |> Plug.Conn.halt()

        # A refused key, a missing file, a directory, a link that leaves the root
        # and any other file-system error look the same to the requester.
        {:error, _reason} ->
          conn |> Plug.Conn.send_resp(404, "Not Found") |> Plug.Conn.halt()
      end
    end

    # The plug cannot know the charset of a text; `utf-8` is what it says of
    # one, and nothing of any other type
    defp charset("text/" <> _), do: "utf-8"
    defp charset(_content_type), do: nil

    # A file is written beside its key and renamed into place, never changed
    # in place, so its time and its size name its bytes. The time counts
    # seconds: only a file replaced within one by another of the same size
    # would share the tag, and no key is given to a second file.
    defp respond(conn, path, %File.Stat{size: size, mtime: mtime}, headers, cache_control) do
      etag = ~s("#{hex(mtime)}-#{hex(size)}")

      conn =
        conn
        |> Plug.Conn.put_resp_header("etag", etag)
        |> Plug.Conn.put_resp_header("last-modified", Conditional.date(mtime))
        |> Plug.Conn.put_resp_header("accept-ranges", "bytes")

      cached = &Plug.Conn.put_resp_header(&1, "cache-control", cache_control)

      if Conditional.not_modified?(conn, etag, mtime) do
        conn |> cached.() |> Plug.Conn.send_resp(304, "") |> Plug.Conn.halt()
      else
        part = Conditional.part(conn, size, etag, true)
        send_part(conn, path, size, part, &(&1 |> headers.() |> cached.()))
      end
    end

    defp hex(integer), do: integer |> Integer.to_string(16) |> String.downcase()

    # sobelow_skip ["Traversal.SendFile"]
    defp send_part(conn, path, _size, :whole, headers),
      do: conn |> headers.() |> Plug.Conn.send_file(200, path) |> Plug.Conn.halt()

    # sobelow_skip ["Traversal.SendFile"]
    defp send_part(conn, path, size, {:range, first, last}, headers) do
      conn
      |> headers.()
      |> Plug.Conn.put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
      |> Plug.Conn.send_file(206, path, first, last - first + 1)
      |> Plug.Conn.halt()
    end

    defp send_part(conn, _path, size, :unsatisfiable, _headers) do
      conn
      |> Plug.Conn.put_resp_header("content-range", "bytes */#{size}")
      |> Plug.Conn.send_resp(416, "Range Not Satisfiable")
      |> Plug.Conn.halt()
    end

    defp signed_request(conn, key, opts) do
      case SignedRequest.verify(conn, key, opts) do
        {:ok, access} -> {:ok, access}
        {:error, _reason} -> {:error, :forbidden}
      end
    end
  end
end
