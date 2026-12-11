defmodule AshStorage.Plug.Redirect do
  @moduledoc """
  A Plug that redirects to the storage service's URL instead of proxying file bytes.

  Useful when you want to:
  - Apply application-level auth/signature checks before granting access, but
  - Avoid the cost of streaming bytes through the application (presigned S3/Azure
    URLs let the client fetch directly from the storage service).

  Compared to `AshStorage.Plug.Proxy`, this plug never reads the file from
  the underlying service. It calls `url/3` and issues an HTTP redirect. It
  does not ask the service whether the key exists: a redirect for a missing
  key leads to the `404` of the service, and a check would cost a request to
  the service per redirect.

  ## Usage

  In your router:

      forward "/storage", AshStorage.Plug.Redirect,
        service: {AshStorage.Service.S3, bucket: "my-bucket", region: "us-east-1"}

  Or on a service the blob resource declares:

      forward "/storage", AshStorage.Plug.Redirect,
        blob_resource: MyApp.Storage.Blob,
        service: :primary

  With signed URL verification (matches `AshStorage.Plug.Proxy`):

      forward "/storage", AshStorage.Plug.Redirect,
        service: {AshStorage.Service.S3, bucket: "my-bucket"},
        secret: "a-long-secret-key"

  ## Options

  - `:service` - (required) the storage service: a `{module, opts}` tuple, or
    the name of a service that `:blob_resource` declares, resolved on each
    request, so a definition from runtime configuration is seen. The service
    must grant `:serve_by_key` and `:url`, and its definition must not have
    `:tenant_opts`: a request has a key and no tenant. A mount that breaks
    one of these raises `ArgumentError`, in `init/1` where its options show
    it, else on each request.
  - `:blob_resource` - the blob resource that declares the service `:service`
    names. A tuple can be given with it, for a service, such as
    `AshStorage.Service.Mirror`, that names other services.
  - `:secret` - the secret for verifying signed URLs: a binary, a list of
    binaries (for rotation), or a zero-arity function or `{module, function, args}`
    that returns one. When set, a request without a valid `token` parameter for
    its key gets `403`. See [Signed URLs](serving.md#signed-urls).
  - `:max_lifetime_seconds` - the longest lifetime a signed URL may have been
    issued with, a positive integer. A URL issued for longer gets `403`, however
    much time it has left. Requires `:secret`. See
    [Limiting lifetime](serving.md#limiting-lifetime).
  - `:status` - HTTP status for the redirect (default: `302`)
  - `:inline` - content types that may render in the browser: `:none` (default),
    `:images`, `:documents`, or a list such as `["image/png", "application/pdf"]`.
  - `:content_type_fallback` - content type assumed when the key has no
    recognisable extension (default: `"application/octet-stream"`)

  ## Disposition and content type

  Only `GET` and `HEAD` are answered (`405` otherwise), and the redirect carries
  `X-Content-Type-Options: nosniff`. The file itself is served by the storage
  service, so the plug passes its decision to the service's `url/3` as an
  `AshStorage.Service.UrlOptions`:

  - unless the content type is in `:inline`, or when a download is forced,
    `disposition: :attachment`;
  - for an allowed type, `disposition: :inline` and `content_type:` with
    that type;
  - the filename, after removing quotes, backslashes, control characters
    and path separators.

  The service carries the decision only if it grants `:url_disposition`.
  When the decision is `:attachment` and the service does not grant it, the
  plug answers `403` and logs a warning: the file could otherwise render in
  the browser. An `:inline` decision is redirected either way.

  The service's answer: a URL is redirected to; `AshStorage.Error.NotFound`
  is `404`; any other error is `502`, with the error logged.

  On a signed mount the token decides whether a download is forced and gives
  the filename; the `disposition` and `filename` query parameters are ignored.
  On an unsigned mount `?disposition=attachment` forces a download, `?filename=`
  gives the filename, and other `?disposition=` values are ignored.

  A request whose key is empty, contains a control character, starts with `/`
  or `\\`, or has a `..` segment gets `404` before the signature is checked and
  without a call to the service. See [Storage keys](storage-keys.md).

  On a signed mount the content type comes from the token's content type, else
  from the extension of the token's filename, else from the key. On an unsigned
  mount it comes from the key's extension. Generated keys have none, so there
  `:inline` only takes effect for keys with an extension, or through
  `:content_type_fallback` on a mount that holds one kind of file.

  Which services grant `:url_disposition`: S3 and Azure with
  `presigned: true` (Azure when it signs the URL itself, not with a
  configured SAS token), Disk with a `:secret`, where the disposition
  travels in the token to `AshStorage.Plug.DiskServe` (inline rendering
  then needs `inline:` on both mounts), and a Mirror whose primary does.
  Plain S3 and Azure URLs and unsigned Disk URLs do not. See
  [Serving files](serving.md).
  """

  @behaviour Plug

  require Logger

  alias AshStorage.Plug.KeyService
  alias AshStorage.Plug.ResponseMetadata
  alias AshStorage.Plug.SignedRequest

  @impl true
  def init(opts) do
    opts
    |> ResponseMetadata.init()
    |> Map.merge(SignedRequest.init(opts))
    |> Map.merge(%{
      mount: KeyService.init(__MODULE__, opts),
      status: Keyword.get(opts, :status, 302)
    })
  end

  @impl true
  def call(conn, opts) do
    conn = ResponseMetadata.put_nosniff(conn)

    if ResponseMetadata.allowed_method?(conn),
      do: serve(conn, opts),
      else: ResponseMetadata.method_not_allowed(conn)
  end

  defp serve(conn, opts) do
    {module, ctx} = KeyService.resolve!(__MODULE__, opts.mount, [:serve_by_key, :url])
    opts = Map.merge(opts, %{service_mod: module, ctx: ctx})
    key = conn.path_info |> Enum.join("/")

    if match?({:error, _}, AshStorage.Key.validate_lookup(key)) do
      conn |> Plug.Conn.send_resp(404, "Not Found") |> Plug.Conn.halt()
    else
      case SignedRequest.verify(conn, key, opts) do
        {:ok, access} ->
          redirect(conn, key, opts.ctx, url_options(conn, access, key, opts), opts)

        {:error, _reason} ->
          conn |> Plug.Conn.send_resp(403, "Forbidden") |> Plug.Conn.halt()
      end
    end
  end

  defp redirect(conn, key, ctx, %{disposition: :attachment} = options, opts) do
    if AshStorage.Pipeline.Service.granted?(opts.service_mod, ctx, :url_disposition) do
      send_url(conn, key, ctx, options, opts)
    else
      Logger.warning(
        "AshStorage.Plug.Redirect refused a download: #{inspect(opts.service_mod)} does " <>
          "not grant :url_disposition, so its URL cannot force one"
      )

      conn |> Plug.Conn.send_resp(403, "Forbidden") |> Plug.Conn.halt()
    end
  end

  defp redirect(conn, key, ctx, options, opts), do: send_url(conn, key, ctx, options, opts)

  defp send_url(conn, key, ctx, options, opts) do
    case AshStorage.Pipeline.Service.url(opts.service_mod, key, ctx, options) do
      {:ok, url} ->
        conn
        |> Plug.Conn.put_resp_header("location", url)
        |> Plug.Conn.put_resp_header("cache-control", "no-store, private")
        |> Plug.Conn.send_resp(opts.status, "")
        |> Plug.Conn.halt()

      {:error, %AshStorage.Error.NotFound{}} ->
        conn |> Plug.Conn.send_resp(404, "Not Found") |> Plug.Conn.halt()

      {:error, error} ->
        Logger.error("AshStorage.Plug.Redirect could not get a URL: #{describe(error)}")
        conn |> Plug.Conn.send_resp(502, "Bad Gateway") |> Plug.Conn.halt()
    end
  end

  defp describe(error) when is_exception(error), do: Exception.message(error)
  defp describe(error), do: inspect(error)

  # The plug never widens: it asks for an attachment unless the type is
  # allowed. On an unsigned mount the filename comes from the query, and the
  # requester does not get to choose the content type with it.
  defp url_options(conn, access, key, opts) do
    request = ResponseMetadata.request_params(conn, access)

    content_type =
      ResponseMetadata.content_type(
        declared: request.content_type,
        filename: if(access != :unsigned, do: request.filename),
        key: key,
        fallback: opts.content_type_fallback
      )

    case ResponseMetadata.disposition(content_type, opts.inline, request.disposition) do
      :attachment ->
        %AshStorage.Service.UrlOptions{disposition: :attachment, filename: request.filename}

      :inline ->
        %AshStorage.Service.UrlOptions{
          disposition: :inline,
          filename: request.filename,
          content_type: content_type
        }
    end
  end
end
