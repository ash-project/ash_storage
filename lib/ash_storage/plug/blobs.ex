if Code.ensure_loaded?(Plug.Conn) do
  defmodule AshStorage.Plug.Blobs do
    @moduledoc """
    A Plug that serves the blobs of a blob resource through the application,
    at the URLs that the URL calculations and
    `AshStorage.Operations.blob_url/2` make.

    ## Usage

    In your router:

        forward "/storage/blobs", AshStorage.Plug.Blobs,
          blob_resource: MyApp.Storage.Blob,
          inline: ["image/png", "image/jpeg", "application/pdf"]

    The blob resource needs a `signing_secret`, and the same path as its
    `base_url`, which the URLs start with:

        blob do
          signing_secret fn -> Application.fetch_env!(:my_app, :blob_signing_secret) end
          base_url "/storage/blobs"
        end

    A URL is `<mount>/<token>/<name>`. The token is signed with the blob
    resource's `signing_secret`, for serving blobs only, and names the blob's
    primary key, the blob resource, the tenant, and the disposition when the
    URL asks for one. It is not encrypted: whoever holds the URL can read
    them. The name is for people and logs, and the plug does not read it.
    Whoever holds the URL can fetch the file until the token expires. The
    URL calculations of an attachment that serves through the application
    make one (see `serve_through` in the serving guide), and so does
    `AshStorage.Operations.blob_url/2`:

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
    - `:variant_wait_seconds` - how long a request for a variant that
      another call is generating waits for it, a non-negative integer
      (default: 15). See "Variants" below.
    - `:max_lifetime_seconds` - the longest lifetime a token may have been
      issued with, a positive integer. A token issued for longer gets `403`,
      however much time it has left. It must be at least the blob resource's
      `app_url_lifetime`, the lifetime of a URL from the URL calculations,
      and from `blob_url/2` without `:expires_in`.
    - `:redirect` - names of services the blob resource declares, `[]` by
      default. A `GET` for a blob of one of them is redirected to the
      service's URL. See "Redirects" below.

    `init/1` raises `ArgumentError` on an option it does not know, on a module
    that is not a blob resource, on a blob resource without a
    `signing_secret`, on a `:max_lifetime_seconds` below the blob
    resource's `app_url_lifetime`, and on a `:redirect` name the blob
    resource does not declare. Under `Plug.Router` and `Plug.Builder`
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
    download), `Content-Length` from its `byte_size`, `ETag` from its
    checksum when it has one, `Accept-Ranges: bytes` when the service grants
    `:range` and the row has a `byte_size`, `X-Content-Type-Options: nosniff`
    and `Cache-Control: private, no-cache`, so that a browser may keep the
    file and asks again with the `ETag`, and a shared cache does not keep
    what a signed URL returned. They also carry
    `Referrer-Policy: no-referrer`: the token is in the path, and a document
    shown in the page would otherwise hand its URL to whatever it links to.
    A `HEAD` is answered from the row, without asking the service, when the
    mount is in front of `Plug.Head`. See "`HEAD` and `Plug.Head`" below.

    ## `HEAD` and `Plug.Head`

    `Plug.Head` turns a `HEAD` into a `GET`, and a Phoenix endpoint runs it
    before the router. Behind it the plug cannot tell the two apart: it reads
    the file from the service, weighs a `Range` and redirects under
    `:redirect`, as for a `GET`, and the server drops the body. For a `HEAD`
    that reads no file, mount the plug in front of `Plug.Head`, for example
    in a small router that the endpoint names above it:

        defmodule MyAppWeb.Files do
          use Plug.Router

          plug :match
          plug :dispatch

          forward "/storage/blobs",
            to: AshStorage.Plug.Blobs,
            init_opts: [blob_resource: MyApp.Storage.Blob]

          match _, do: conn
        end

        # in the endpoint
        plug MyAppWeb.Files
        plug Plug.Head

    ## Conditional and range requests

    An `If-None-Match` that matches the `ETag`, or is `*`, gets `304` without
    asking the service, on a `GET` and on a `HEAD`. One range on a `GET`,
    `bytes=first-last`, `bytes=first-` or `bytes=-length`, gets `206` with
    `Content-Range` when the service grants `:range` and the row has a
    `byte_size`, and one that starts past the end gets `416` with
    `Content-Range: bytes */<size>`. Several ranges, a range of another form,
    a service without `:range`, and any range of an empty file get the whole
    file with `200`. An `If-Range` is compared with the `ETag`: when it does
    not match, or is a date, the whole file is sent. A `HEAD` weighs neither
    `Range` nor `If-Range`, and gets `200` with the whole length.
    `If-Match` and `If-Unmodified-Since` are not weighed.

    `403`, `404`, `416`, `500`, `502` and `503` carry
    `Cache-Control: no-store` and a body that names only the status; the
    detail of an error is logged. An exception is raised to the server,
    which answers it.

    ## Variants

    A token can name a variant of the blob: with `r`, `a` and `v`, the host
    resource, the attachment and the variant's name, `b` names the source
    blob. A token with only some of the three gets `403`. After the source is
    read as above:

    1. the declaration is looked up among the hosts of the blob resource's
       attachment resources, compared as text, so no atom is made: `404`
       when the host, the attachment or the variant is not declared;
    2. a source whose service cannot be resolved: `502`, logged, as for the
       blob;
    3. a variant that does not accept the source's content type: `404`;
    4. a ready variant is sent, and every header, range and conditional
       request is answered from the variant's row;
    5. a variant that failed and is not due again, or is not applicable:
       `404`;
    6. a variant another call is generating is waited for: its row is read
       again every 250 ms, with no lock and no transaction open, for up to
       `:variant_wait_seconds`, and then the answer is `503` with
       `Retry-After: 5`. A row that becomes ready is sent, one that fails is
       `404`, and one that goes away is generated by the request;
    7. otherwise the request claims the variant, generates it and sends it.
       A source whose service has no file for it is `404`, logged, as for
       the blob; another failure is `500`, logged. Both leave the variant
       `:failed`, to be tried again by a request once the blob resource's
       `variant_timeout` has passed.

    A source that goes while the request waits or generates is `404`, as a
    missing blob is. A request whose process dies while it generates, as
    when the server stops it because the client left, gives the variant up:
    the next request generates it at once.

    A `HEAD` runs the same steps. The generation runs as the library's calls
    run, in the token's tenant and without an actor.

    ## Redirects

    A `GET` for a blob whose row names a service in `:redirect` is answered,
    after the token, the row and `If-None-Match` are checked, with `302` to
    the service's URL, from `c:AshStorage.Service.url/3` with an
    `AshStorage.Service.UrlOptions` of the disposition, the filename and the
    content type the plug would have sent, the filename cleaned as for the
    header. Its `expires_in` is what is left of the token, but at least 60
    seconds, so a URL that expires does not outlive the token by more than
    a minute; whoever gets it can use it until it expires, without the
    application. A service whose URLs never expire, such as one that gives
    an object's plain URL, gives that lasting URL to whoever is redirected.

    A download that the service cannot force, without
    `:url_disposition`, a service without `:url`, and a service that gives
    no URL within the limit, as Azure with a configured SAS token, get
    `502`, logged with the blob's id and the capability or the error, never
    with the URL or the token; the file is not sent instead. A type in `:inline` is redirected over a
    service without `:url_disposition`. A service that has no file for the
    blob gets `404`, logged. The `302` carries `Cache-Control: no-store` and
    `Referrer-Policy: no-referrer`, and no `ETag`. A `Range` is left to the
    service, and a `HEAD` is answered from the row with `200`. A variant is
    found, waited for or generated as above, then redirected by its row.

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
    Azure: whoever holds valid URLs can hold the pool this way.
    """

    @behaviour Plug

    require Logger

    alias AshStorage.BlobResource.Info, as: BlobInfo
    alias AshStorage.Pipeline.{BlobKey, Scope}
    alias AshStorage.Plug.{ResponseMetadata, SignedRequest, StreamedBody}

    @options [:blob_resource, :inline, :max_lifetime_seconds, :redirect, :variant_wait_seconds]

    # The shortest life of the service's URL a redirect sends a client to,
    # however little the token has left
    @min_redirect_seconds 60

    # What a request that waits for a variant another call is generating is
    # told when the wait ends
    @retry_after "5"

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
        max_lifetime_seconds: max_lifetime,
        redirect: redirect!(blob_resource, Keyword.get(opts, :redirect, [])),
        variant_wait_ms: variant_wait!(Keyword.get(opts, :variant_wait_seconds, 15)) * 1000
      }
    end

    # Names the blob resource declares. What the services grant is not
    # checked here: `config/runtime.exs` may change a definition after the
    # router compiles.
    defp redirect!(blob_resource, names) when is_list(names) do
      if not Enum.all?(names, &is_atom/1), do: invalid_redirect!(names)

      case names -- AshStorage.Services.names(blob_resource) do
        [] ->
          Enum.uniq(names)

        unknown ->
          raise ArgumentError,
                "#{inspect(__MODULE__)}: `:redirect` names #{inspect(unknown)}, which " <>
                  "#{inspect(blob_resource)} does not declare. Declared: " <>
                  inspect(AshStorage.Services.names(blob_resource))
      end
    end

    defp redirect!(_blob_resource, other), do: invalid_redirect!(other)

    defp invalid_redirect!(other) do
      raise ArgumentError,
            "#{inspect(__MODULE__)}: invalid `:redirect` #{inspect(other)}. " <>
              "Expected a list of service names"
    end

    defp variant_wait!(seconds) when is_integer(seconds) and seconds >= 0, do: seconds

    defp variant_wait!(other) do
      raise ArgumentError,
            "#{inspect(__MODULE__)}: invalid `:variant_wait_seconds` #{inspect(other)}. " <>
              "Expected a non-negative integer"
    end

    # A cap below the blob resource's lifetime would refuse every URL of the
    # calculations, and every one of `blob_url/2` without `:expires_in`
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
           {:ok, source} <- read(claims, scope, opts),
           {:ok, blob} <- variant(source, claims, scope, opts),
           {:ok, service} <- service(blob, scope) do
        respond(conn, blob, service, claims, opts)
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
          cond do
            Map.has_key?(claims, "n") and not is_binary(claims["n"]) -> {:error, 403}
            not variant_claims?(claims) -> {:error, 403}
            true -> {:ok, claims}
          end

        _ ->
          {:error, 403}
      end
    end

    # A token names a variant with all three claims, as strings, or with none
    defp variant_claims?(claims) do
      case Enum.map(["r", "a", "v"], &Map.get(claims, &1)) do
        [nil, nil, nil] -> true
        values -> Enum.all?(values, &is_binary/1)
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

    # The variant the token names, of the source blob it read: found by the
    # declaration that the token's host and attachment name now, generated if
    # no call has, waited for while another call generates it
    defp variant(source, %{"v" => variant_name} = claims, scope, opts) do
      with {:ok, {host, attachment}} <-
             AshStorage.Pipeline.Definitions.declared(
               opts.blob_resource,
               claims["r"],
               claims["a"]
             ),
           %{} = variant_def <-
             Enum.find(attachment.variants || [], &(to_string(&1.name) == variant_name)),
           # a source whose service cannot be resolved is answered as the blob is
           {:ok, _service} <- service(source, scope) do
        {:ok, target} = AshStorage.Pipeline.resolve(host, attachment.name)

        source
        |> AshStorage.VariantGenerator.generate_or_wait(
          variant_def,
          target,
          scope,
          :request,
          opts.variant_wait_ms
        )
        |> variant_result(source, variant_name)
      else
        {:error, 502} = error -> error
        _not_declared -> {:error, 404}
      end
    end

    defp variant(source, _claims, _scope, _opts), do: {:ok, source}

    defp variant_result({:ok, variant}, _source, _name), do: {:ok, variant}
    defp variant_result({:error, :variant_in_progress}, _source, _name), do: {:error, 503}

    # a source that went while the request waited or generated, as a
    # missing blob
    defp variant_result({:error, reason}, _source, _name)
         when reason in [
                :not_accepted,
                :not_applicable,
                :failed,
                :variant_source,
                :blob_not_found
              ],
         do: {:error, 404}

    defp variant_result({:error, %AshStorage.Error.NotFound{}}, source, _name) do
      log_error(source, "its service has no file for it", nil)
      {:error, 404}
    end

    defp variant_result({:error, error}, source, name) do
      log_error(source, "its variant #{inspect(name)} could not be generated", error)
      {:error, 500}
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

    # `If-None-Match` is weighed before `Range`, as RFC 9110 orders them
    defp respond(conn, blob, {module, ctx} = service, claims, opts) do
      etag = etag(blob)

      ranges? =
        is_integer(blob.byte_size) and AshStorage.Pipeline.Service.granted?(module, ctx, :range)

      validators = &(&1 |> put_etag(etag) |> put_accept_ranges(ranges?))

      cond do
        none_match?(conn, etag) ->
          conn
          |> validators.()
          |> Plug.Conn.put_resp_header("cache-control", "private, no-cache")
          |> Plug.Conn.send_resp(304, "")
          |> Plug.Conn.halt()

        conn.method == "GET" and ctx.service in opts.redirect ->
          redirect(conn, blob, service, claims, opts)

        true ->
          case part(conn, blob.byte_size, etag, ranges?) do
            :unsatisfiable ->
              conn
              |> validators.()
              |> Plug.Conn.put_resp_header("content-range", "bytes */#{blob.byte_size}")
              |> send_status(416)

            part ->
              headers = &(&1 |> validators.() |> put_headers(blob, claims, part, opts))
              send_part(conn, blob, service, part, headers)
          end
      end
    end

    # The service's URL, for the disposition, name and type the plug would
    # have sent, living no longer than the token, but at least a minute. A
    # `Range` is the service's to answer. Neither the URL nor the token is
    # logged.
    defp redirect(conn, blob, {_module, ctx} = service, claims, opts) do
      {content_type, request} = metadata(blob, claims)

      options = %AshStorage.Service.UrlOptions{
        disposition: ResponseMetadata.disposition(content_type, opts.inline, request.disposition),
        filename: ResponseMetadata.sanitize_filename(blob.filename),
        content_type: content_type,
        expires_in: max(claims["e"] - System.system_time(:second), @min_redirect_seconds)
      }

      case AshStorage.Pipeline.BlobUrl.redirect_url(blob, service, options) do
        {:ok, url} ->
          conn
          |> Plug.Conn.put_resp_header("location", url)
          |> Plug.Conn.put_resp_header("cache-control", "no-store")
          |> Plug.Conn.put_resp_header("referrer-policy", "no-referrer")
          |> Plug.Conn.send_resp(302, "")
          |> Plug.Conn.halt()

        {:error, %AshStorage.Error.NotFound{}} ->
          log_error(blob, "its service has no file for it", nil)
          send_status(conn, 404)

        {:error, %AshStorage.Error.Unsupported{capability: capability}} when capability != nil ->
          log_error(
            blob,
            "it is redirected to its service #{inspect(ctx.service)}, which does not grant " <>
              "#{inspect(capability)}" <> forced(capability),
            nil
          )

          send_status(conn, 502)

        {:error, error} ->
          log_error(blob, "its service gave no URL to redirect to", error)
          send_status(conn, 502)
      end
    end

    defp forced(:url_disposition), do: ", which the download needs"
    defp forced(_capability), do: ""

    # The content type of the response, and what of it the token decides
    defp metadata(blob, claims) do
      content_type =
        ResponseMetadata.content_type(declared: blob.content_type, filename: blob.filename)

      {content_type,
       %{
         disposition: if(claims["d"] == "attachment", do: :attachment),
         filename: blob.filename,
         content_type: nil
       }}
    end

    # The row's checksum, when it can be an entity tag
    defp etag(%{checksum: checksum}) when is_binary(checksum) do
      if Regex.match?(~r/\A[\x21\x23-\x7E]+\z/, checksum), do: ~s("#{checksum}")
    end

    defp etag(_blob), do: nil

    defp put_etag(conn, nil), do: conn
    defp put_etag(conn, etag), do: Plug.Conn.put_resp_header(conn, "etag", etag)

    defp put_accept_ranges(conn, true),
      do: Plug.Conn.put_resp_header(conn, "accept-ranges", "bytes")

    defp put_accept_ranges(conn, false), do: conn

    # `*`, or an entity tag that matches by the weak comparison
    defp none_match?(conn, etag) do
      case Plug.Conn.get_req_header(conn, "if-none-match") do
        [] ->
          false

        values ->
          tags = values |> Enum.flat_map(&String.split(&1, ",")) |> Enum.map(&String.trim/1)
          "*" in tags or (etag != nil and Enum.any?(tags, &(weak(&1) == etag)))
      end
    end

    defp weak("W/" <> tag), do: tag
    defp weak(tag), do: tag

    # What of the file the response is: all of it, one range, or a range that
    # cannot be satisfied. Only a `GET` is given a range. Several ranges, a
    # range of another unit or of another form, a stale `If-Range`, a service
    # without `:range` and an empty file get all of it.
    defp part(conn, size, etag, ranges?) do
      with true <- conn.method == "GET" and ranges? and size > 0,
           [value] <- Plug.Conn.get_req_header(conn, "range"),
           true <- if_range?(conn, etag),
           [unit, spec] <- String.split(value, "=", parts: 2),
           "bytes" <- unit |> String.trim() |> String.downcase() do
        range(String.trim(spec), size)
      else
        _ -> :whole
      end
    end

    # A date never matches: the plug sends no `Last-Modified`
    defp if_range?(conn, etag) do
      case Plug.Conn.get_req_header(conn, "if-range") do
        [] -> true
        [value] -> etag != nil and String.trim(value) == etag
        _ -> false
      end
    end

    defp range(spec, size) do
      case Regex.run(~r/\A(\d*)-(\d*)\z/, spec) do
        [_, "", ""] ->
          :whole

        [_, "", suffix] ->
          case String.to_integer(suffix) do
            length when length > 0 -> {:range, max(size - length, 0), size - 1}
            _ -> :unsatisfiable
          end

        [_, first, last] ->
          first = String.to_integer(first)
          last = if last == "", do: nil, else: String.to_integer(last)

          cond do
            last != nil and last < first -> :whole
            first >= size -> :unsatisfiable
            true -> {:range, first, min(last || size - 1, size - 1)}
          end

        nil ->
          :whole
      end
    end

    # sobelow_skip ["XSS.ContentType"]
    defp put_headers(conn, blob, claims, part, opts) do
      {content_type, request} = metadata(blob, claims)

      conn
      |> ResponseMetadata.put_file_headers(content_type, opts.inline, request)
      |> Plug.Conn.put_resp_header("cache-control", "private, no-cache")
      |> Plug.Conn.put_resp_header("referrer-policy", "no-referrer")
      |> put_length(part, blob.byte_size)
    end

    defp put_length(conn, {:range, first, last}, size) do
      conn
      |> Plug.Conn.put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
      |> Plug.Conn.put_resp_header("content-length", Integer.to_string(last - first + 1))
    end

    defp put_length(conn, :whole, size) when is_integer(size),
      do: Plug.Conn.put_resp_header(conn, "content-length", Integer.to_string(size))

    defp put_length(conn, :whole, _size), do: conn

    defp status(:whole), do: 200
    defp status({:range, _first, _last}), do: 206

    # The headers go on once the status is known
    defp send_part(%Plug.Conn{method: "HEAD"} = conn, _blob, _service, part, headers),
      do: conn |> headers.() |> Plug.Conn.send_chunked(status(part)) |> Plug.Conn.halt()

    defp send_part(conn, blob, {module, ctx}, part, headers) do
      case open(module, blob, ctx, part) do
        {:ok, :empty} ->
          empty(conn, blob, part, headers)

        {:ok, body} ->
          conn
          |> headers.()
          |> Plug.Conn.send_chunked(status(part))
          |> send_body(body, blob, part)
          |> Plug.Conn.halt()

        {:error, %AshStorage.Error.NotFound{}} ->
          log_error(blob, "its service has no file for it", nil)
          send_status(conn, 404)

        {:error, error} ->
          log_error(blob, "its service failed", error)
          send_status(conn, 502)
      end
    end

    # An empty file where the response would announce bytes is known before
    # the response starts
    defp empty(conn, blob, part, headers) do
      case expected(part, blob.byte_size) do
        expected when is_integer(expected) and expected > 0 ->
          log_error(blob, "its file is empty, and its byte_size is #{blob.byte_size}", nil)
          send_status(conn, 502)

        _ ->
          conn |> headers.() |> Plug.Conn.send_chunked(status(part)) |> Plug.Conn.halt()
      end
    end

    defp open(module, blob, ctx, part) do
      opts = if match?({:range, _, _}, part), do: [range: Tuple.delete_at(part, 0)], else: []

      with {:ok, enumerable} <- AshStorage.Pipeline.Service.stream(module, blob.key, ctx, opts) do
        StreamedBody.open(enumerable)
      end
    end

    defp expected(:whole, size), do: size
    defp expected({:range, first, last}, _size), do: last - first + 1

    # A failure of the service from here on is raised, as is a file shorter
    # than the row says: the response is not completed, and the client gets
    # fewer bytes than `Content-Length` announced.
    defp send_body(conn, body, blob, part) do
      expected = expected(part, blob.byte_size)

      case StreamedBody.write(conn, body, expected || :infinity) do
        {:done, _conn, sent} when is_integer(expected) and sent < expected ->
          message =
            "AshStorage.Plug.Blobs cut the response for the blob " <>
              "#{inspect(BlobKey.value(blob))} of #{inspect(blob.__struct__)}: its file ended " <>
              "after #{sent} bytes, where the response announced #{expected}; its byte_size " <>
              "is #{blob.byte_size}"

          Logger.error(message)
          raise message

        {:cut, conn, sent} ->
          Logger.error(
            "AshStorage.Plug.Blobs cut the response for the blob " <>
              "#{inspect(BlobKey.value(blob))} of #{inspect(blob.__struct__)} " <>
              "#{cut_at(part)}, #{sent} bytes: its file is longer"
          )

          conn

        {_ended, conn, _sent} ->
          conn
      end
    end

    defp cut_at(:whole), do: "at its byte_size"
    defp cut_at({:range, _first, _last}), do: "at the end of the range"

    defp log_error(blob, what, error) do
      Logger.error(
        "AshStorage.Plug.Blobs could not serve the blob #{inspect(BlobKey.value(blob))} of " <>
          "#{inspect(blob.__struct__)}: #{what}" <> describe(error)
      )
    end

    defp describe(nil), do: ""
    defp describe(error) when is_exception(error), do: ": " <> Exception.message(error)
    defp describe({:transform_failed, text}) when is_binary(text), do: ": " <> text
    defp describe(error), do: ": " <> inspect(error)

    # An answer that is not the file is not kept by any cache, and carries
    # no detail
    # sobelow_skip ["XSS.SendResp"]
    defp send_status(conn, status) do
      body =
        case status do
          403 -> "Forbidden"
          404 -> "Not Found"
          416 -> "Range Not Satisfiable"
          500 -> "Internal Server Error"
          502 -> "Bad Gateway"
          503 -> "Service Unavailable"
        end

      conn
      |> Plug.Conn.put_resp_header("cache-control", "no-store")
      |> put_retry_after(status)
      |> Plug.Conn.send_resp(status, body)
      |> Plug.Conn.halt()
    end

    defp put_retry_after(conn, 503),
      do: Plug.Conn.put_resp_header(conn, "retry-after", @retry_after)

    defp put_retry_after(conn, _status), do: conn
  end
end
