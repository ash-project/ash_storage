defmodule AshStorage.Plug.Blobs do
  @moduledoc """
  A Plug that serves the blobs of a blob resource through the application,
  at the URLs that `AshStorage.Operations.blob_url/2` makes.

  ## Usage

  In your router:

      forward "/storage/blobs", AshStorage.Plug.Blobs,
        blob_resource: MyApp.Storage.Blob,
        inline: ["image/png", "image/jpeg", "application/pdf"]

  The blob resource needs a `signing_secret`, and the same path as its
  `base_url` for `blob_url/2`:

      blob do
        signing_secret fn -> Application.fetch_env!(:my_app, :blob_signing_secret) end
        base_url "/storage/blobs"
      end

  A URL is `<mount>/<token>/<name>`. The token is an `AshStorage.Token` of
  the purpose `serve_blob`, signed with the blob resource's
  `signing_secret`, with the claims of the table there: the blob's primary
  key, the blob resource, the tenant, and the disposition when the URL asks
  for one. The name is for people and logs, and the plug does not read it.
  Whoever holds the URL can fetch the file until the token expires.
  `AshStorage.Operations.blob_url/2` makes one:

      {:ok, url} = AshStorage.Operations.blob_url(blob, serve_through: :app)

  The plug does not need `base_url`, which only the URLs use. See
  [Serving blobs through the application](serving.md#serving-blobs-through-the-application).

  ## Options

  - `:blob_resource` - (required) the blob resource whose blobs the mount
    serves. It must declare a `signing_secret`.
  - `:inline` - content types that may render in the browser: `:none`
    (default), `:images`, `:documents`, or a list such as
    `["image/png", "application/pdf"]`. Every other type is sent as a
    download, and so is every file whose URL asks for one.
  - `:max_lifetime_seconds` - the longest lifetime a token may have been
    issued with, a positive integer. A token issued for longer gets `403`,
    however much time it has left. It must be at least the blob resource's
    `app_url_lifetime`, the lifetime of a URL from `blob_url/2` without
    `:expires_in`.

  `init/1` raises `ArgumentError` on an option it does not know, on a module
  that is not a blob resource, on a blob resource without a
  `signing_secret`, and on a `:max_lifetime_seconds` below the blob
  resource's `app_url_lifetime`. Under `Plug.Router` and `Plug.Builder`
  that is when they compile; under a Phoenix router it is on each request
  to the mount.

  ## Responses

  Only `GET` and `HEAD` are answered (`405` otherwise). A path below the
  mount that is not a token, with or without one more segment, gets `404`;
  a token that does not verify, has expired, was issued for longer than
  `:max_lifetime_seconds`, or names another blob resource, `403`. The blob
  is read in the token's tenant as the library reads, without
  authorization, and one that is missing or not `:stored` gets `404`. A
  blob whose service cannot be resolved gets `502`, and so does any error
  of the service before the first chunk but a missing file, which gets
  `404`; both are logged.

  The headers come from the blob's row: the content type, the disposition
  with the blob's filename (`:inline` decides, and a URL may only ask for a
  download), `Content-Length` from its `byte_size`,
  `X-Content-Type-Options: nosniff` and `Cache-Control: private, no-cache`,
  so that a browser may keep the file and a shared cache does not keep what
  a signed URL returned. They also carry `Referrer-Policy: no-referrer`:
  the token is in the path, and a document shown in the page would
  otherwise hand its URL to whatever it links to. A `HEAD` is answered from
  the row, without asking the service.

  ## Sending

  The body is sent as the service reads it, a chunk at a time, with the
  `Content-Length` of the row. The first chunk is read before the response
  starts. A failure of the service after it is raised, and the response
  is not completed, so a client gets fewer bytes than `Content-Length`
  said and never a file that looks complete. Under Bandit 1.15.0 the
  connection then closed over HTTP/1.0 and HTTP/1.1, and the client failed
  at once; over HTTP/2 the stream was neither ended nor reset, and the
  client failed only when the connection closed, a minute later in the
  run. The plug counts what it sends: a file that ends short of the row's
  `byte_size` is logged with the blob's id and raised in the same way;
  one that runs past it is cut at the row's size and logged. A file that
  is empty where the row has a size gets `502`, logged, since that is
  known before the response starts. When the client leaves, the plug
  stops reading. This was run with curl over HTTP/1.0, HTTP/1.1 and
  HTTP/2, and not behind Cowboy.

  A download holds one connection of the service's read pool, for S3 and
  Azure, as it does through `AshStorage.Plug.Proxy`: whoever holds valid
  URLs can hold the pool this way.
  """

  @behaviour Plug

  require Logger

  alias AshStorage.BlobResource.Info, as: BlobInfo
  alias AshStorage.Pipeline.{BlobKey, Scope}
  alias AshStorage.Plug.{ResponseMetadata, SignedRequest, StreamedBody}

  @options [:blob_resource, :inline, :max_lifetime_seconds]

  @impl true
  def init(opts) do
    case Keyword.keys(opts) -- @options do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "#{inspect(__MODULE__)}: unknown options #{inspect(unknown)}. " <>
                "Expected: #{inspect(@options)}"
    end

    blob_resource = blob_resource!(Keyword.get(opts, :blob_resource))

    if is_nil(BlobInfo.signing_secret(blob_resource)) do
      raise ArgumentError,
            "#{inspect(__MODULE__)}: #{inspect(blob_resource)} has no signing_secret in its " <>
              "blob section, which signs the URLs the plug serves"
    end

    max_lifetime = SignedRequest.max_lifetime!(Keyword.get(opts, :max_lifetime_seconds))
    check_lifetime!(blob_resource, max_lifetime)

    %{
      blob_resource: blob_resource,
      inline: ResponseMetadata.inline_types!(Keyword.get(opts, :inline, :none)),
      max_lifetime_seconds: max_lifetime
    }
  end

  # A cap below the lifetime of the URLs `blob_url/2` makes would refuse
  # every one made without `:expires_in`
  defp check_lifetime!(_blob_resource, nil), do: :ok

  defp check_lifetime!(blob_resource, max_lifetime) do
    lifetime = BlobInfo.seconds(BlobInfo.app_url_lifetime(blob_resource))

    if max_lifetime < lifetime do
      raise ArgumentError,
            "#{inspect(__MODULE__)}: `:max_lifetime_seconds` is #{max_lifetime}, and " <>
              "#{inspect(blob_resource)} issues URLs for #{lifetime} seconds " <>
              "(`app_url_lifetime` in its blob section). The mount would refuse every URL " <>
              "made without `:expires_in`. Lower `app_url_lifetime` or raise the cap"
    end

    :ok
  end

  defp blob_resource!(module) when is_atom(module) and not is_nil(module) do
    if match?({:module, _}, Code.ensure_compiled(module)) and
         Ash.Resource.Info.resource?(module) and
         AshStorage.BlobResource in Spark.extensions(module) do
      module
    else
      raise ArgumentError,
            "#{inspect(__MODULE__)}: #{inspect(module)} is not a blob resource: it does not " <>
              "use the AshStorage.BlobResource extension"
    end
  end

  defp blob_resource!(_module) do
    raise ArgumentError, "#{inspect(__MODULE__)}: `:blob_resource` is required"
  end

  @impl true
  def call(conn, opts) do
    conn = ResponseMetadata.put_nosniff(conn)

    if ResponseMetadata.allowed_method?(conn),
      do: serve(conn, opts),
      else: ResponseMetadata.method_not_allowed(conn)
  end

  defp serve(conn, opts) do
    with {:ok, token} <- token(conn.path_info),
         {:ok, claims} <- verify(token, opts),
         scope = %Scope{tenant: claims["n"], authorize?: false},
         {:ok, blob} <- read(claims, scope, opts),
         {:ok, service} <- service(blob, scope) do
      respond(conn, blob, service, fn conn -> put_headers(conn, blob, claims, opts) end)
    else
      {:error, status} -> send_status(conn, status)
    end
  end

  defp token([token]), do: {:ok, token}
  defp token([token, _name]), do: {:ok, token}
  defp token(_path), do: {:error, 404}

  defp verify(token, opts) do
    secret = BlobInfo.signing_secret(opts.blob_resource)

    resource = inspect(opts.blob_resource)

    # A token of another blob resource with the same secret names another
    # resource's blob, whatever its key; a tenant of another form is refused
    # rather than read
    case AshStorage.Token.verify(token, secret,
           purpose: :serve_blob,
           max_lifetime_seconds: opts.max_lifetime_seconds
         ) do
      {:ok, %{"b" => blob_id, "m" => ^resource} = claims} when is_binary(blob_id) ->
        case claims do
          %{"n" => tenant} when not is_binary(tenant) -> {:error, 403}
          _ -> {:ok, claims}
        end

      _ ->
        {:error, 403}
    end
  end

  # The library's read, as an attach by signed id reads the blob
  defp read(claims, scope, opts) do
    case Ash.get(opts.blob_resource, claims["b"], Scope.to_opts(scope, action: :read_blobs)) do
      {:ok, %{state: :stored} = blob} -> {:ok, blob}
      {:ok, _blob} -> {:error, 404}
      {:error, %Ash.Error.Invalid{}} -> {:error, 404}
      {:error, error} -> raise Ash.Error.to_error_class(error)
    end
  end

  defp service(blob, scope) do
    case AshStorage.Pipeline.Service.for_blob(blob, scope) do
      {:ok, service} ->
        {:ok, service}

      {:error, error} ->
        log_error(blob, "its service cannot be resolved", error)
        {:error, 502}
    end
  end

  # sobelow_skip ["XSS.ContentType"]
  defp put_headers(conn, blob, claims, opts) do
    content_type =
      ResponseMetadata.content_type(declared: blob.content_type, filename: blob.filename)

    request = %{
      disposition: if(claims["d"] == "attachment", do: :attachment),
      filename: blob.filename,
      content_type: nil
    }

    conn
    |> ResponseMetadata.put_file_headers(content_type, opts.inline, request)
    |> Plug.Conn.put_resp_header("cache-control", "private, no-cache")
    |> Plug.Conn.put_resp_header("referrer-policy", "no-referrer")
    |> put_length(blob.byte_size)
  end

  defp put_length(conn, size) when is_integer(size),
    do: Plug.Conn.put_resp_header(conn, "content-length", Integer.to_string(size))

  defp put_length(conn, _size), do: conn

  # The headers go on once the status is known to be 200
  defp respond(%Plug.Conn{method: "HEAD"} = conn, _blob, _service, headers),
    do: conn |> headers.() |> Plug.Conn.send_chunked(200) |> Plug.Conn.halt()

  defp respond(conn, blob, {module, ctx}, headers) do
    case open(module, blob, ctx) do
      {:ok, :empty} when is_integer(blob.byte_size) and blob.byte_size > 0 ->
        log_error(blob, "its file is empty, and its byte_size is #{blob.byte_size}", nil)
        send_status(conn, 502)

      {:ok, body} ->
        conn
        |> headers.()
        |> Plug.Conn.send_chunked(200)
        |> send_body(body, blob)
        |> Plug.Conn.halt()

      {:error, %AshStorage.Error.NotFound{}} ->
        log_error(blob, "its service has no file for it", nil)
        send_status(conn, 404)

      {:error, error} ->
        log_error(blob, "its service failed", error)
        send_status(conn, 502)
    end
  end

  defp open(module, blob, ctx) do
    with {:ok, enumerable} <- AshStorage.Pipeline.Service.stream(module, blob.key, ctx) do
      StreamedBody.open(enumerable)
    end
  end

  # A failure of the service from here on is raised, as is a file shorter
  # than the row says: the response is not completed, and the client gets
  # fewer bytes than `Content-Length` announced.
  defp send_body(conn, body, blob) do
    size = blob.byte_size

    case StreamedBody.write(conn, body, size || :infinity) do
      {:done, _conn, sent} when is_integer(size) and sent < size ->
        message =
          "AshStorage.Plug.Blobs cut the response for the blob " <>
            "#{inspect(BlobKey.value(blob))} of #{inspect(blob.__struct__)}: its file ended " <>
            "after #{sent} bytes, and its byte_size is #{size}"

        Logger.error(message)
        raise message

      {:cut, conn, sent} ->
        Logger.error(
          "AshStorage.Plug.Blobs cut the response for the blob " <>
            "#{inspect(BlobKey.value(blob))} of #{inspect(blob.__struct__)} at its byte_size, " <>
            "#{sent} bytes: its file is longer"
        )

        conn

      {_ended, conn, _sent} ->
        conn
    end
  end

  defp log_error(blob, what, error) do
    Logger.error(
      "AshStorage.Plug.Blobs could not serve the blob #{inspect(BlobKey.value(blob))} of " <>
        "#{inspect(blob.__struct__)}: #{what}" <> describe(error)
    )
  end

  defp describe(nil), do: ""
  defp describe(error) when is_exception(error), do: ": " <> Exception.message(error)
  defp describe(error), do: ": " <> inspect(error)

  # sobelow_skip ["XSS.SendResp"]
  defp send_status(conn, status) do
    body =
      case status do
        403 -> "Forbidden"
        404 -> "Not Found"
        502 -> "Bad Gateway"
      end

    conn |> Plug.Conn.send_resp(status, body) |> Plug.Conn.halt()
  end
end
