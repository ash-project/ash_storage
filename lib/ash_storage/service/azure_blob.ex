if Code.ensure_loaded?(Req) do
  defmodule AshStorage.Service.AzureBlob do
    @moduledoc """
    A storage service for Azure Blob Storage.

    Uses `Req` and Azure Blob Storage SAS URLs for HTTP operations. The service can
    either append a configured SAS token or generate short-lived per-blob SAS tokens
    from an account key.

    ## Configuration

        services do
          service :primary,
                  {AshStorage.Service.AzureBlob,
                   account: "myaccount",
                   container: "uploads",
                   account_key_env: "AZURE_STORAGE_ACCOUNT_KEY",
                   presigned: true}
        end

    A blob's row holds only the name of its service, so every call, an
    upload or a purge that starts from the row, uses the definition as it is
    configured then. Prefer `:account_key_env` or `:sas_token_env` over
    literal secrets in source; literal `:account_key` and `:sas_token` values,
    set in `config/runtime.exs` for example, work for every call as well.

    ## Options

    - `:account` - (required) the Azure Storage account name
    - `:container` - (required) the blob container name
    - `:account_key` - base64-encoded storage account key. Falls back to the
      environment variable named by `:account_key_env`
    - `:account_key_env` - environment variable to read the account key from
      (default: `"AZURE_STORAGE_ACCOUNT_KEY"`)
    - `:sas_token` - pre-generated SAS token to append to requests. Falls back to
      the environment variable named by `:sas_token_env`
    - `:sas_token_env` - environment variable to read the SAS token from
      (default: `"AZURE_STORAGE_SAS_TOKEN"`)
    - `:endpoint_url` - custom endpoint URL. Useful for Azurite, e.g.
      `"http://127.0.0.1:10000/devstoreaccount1"`
    - `:public_base_url` - base URL for file URLs, `http` or `https`, such as
      a CDN or custom domain. The container name is not added. Not used
      with `presigned: true`, nor for requests and direct uploads
    - `:prefix` - optional key prefix (e.g. `"uploads/"`)
    - `:cache_control` - a header value, such as
      `"public, max-age=31536000, immutable"`, stored with each blob as its
      `Cache-Control` property, which Azure sends with the blob. `upload/3`
      sends it, and a direct upload's target names it as
      `x-ms-blob-cache-control`; the SAS does not bind it. With
      `presigned: true` and no configured SAS token it is also put into the
      SAS as `rscc`, so that the response to a URL has it for a blob stored
      before the option was set. It goes for every file of the service, so
      give public and private files a service each
    - `:presigned` - when `true`, `url/3` returns a read SAS URL. Otherwise it
      returns the unsigned/public blob URL, under `:public_base_url` when
      that is set
    - `:expires_in` - default SAS expiration for `url/3`, in seconds (default: `3600`).
      The `expires_in` of the `AshStorage.Service.UrlOptions` shortens it,
      and never lengthens it. A URL signed with a configured SAS token lives
      as the token does, so with `presigned: true`, a configured SAS token
      and an `expires_in` in the URL options, `url/3` returns
      `AshStorage.Error.Unsupported` with the reason
      `:expires_in_with_sas_token` and no URL. Without an `expires_in` it
      returns the blob's URL with the configured token.
    - `:content_type` - the content type `upload/3` stores a file with when
      its source has none. A file attached without a type has
      `application/octet-stream`, and is stored with that. A direct
      upload's target names the type the upload declares. With
      `presigned: true` the option is also the content type of the response
      to a URL, unless the disposition of the
      `AshStorage.Service.UrlOptions` brings another
    - `:service_version` - Azure Storage service version for SAS generation
      (default: `"2020-12-06"`)
    - `:signed_protocol` - SAS protocol restriction. Defaults to `"https"`, or
      `"https,http"` for `http://` endpoints
    - `:read_pool_size` - the most reads of the endpoint open at once, a
      positive integer (default: `50`). See "Reads" below
    - `:read_pool_timeout` - how long a read waits for a connection of the
      read pool, in milliseconds (default: `5000`)

    ## Azure setup

    Create a StorageV2 account and a private blob container. For account-key SAS
    generation, make a storage account key available to the application, preferably
    through `:account_key_env`. Alternatively, configure a pre-generated container
    or account SAS through `:sas_token_env`.

    Configured SAS tokens are reused for every operation. They must be scoped to
    the target container/account and include the permissions needed by each flow:
    read (`r`) for downloads/URLs/existence checks, create/write (`c`, `w`) for
    uploads, and delete (`d`) for purge/delete.

    With a configured SAS token the service takes no direct uploads: the
    target a client receives would carry the token itself, for the whole
    container and as long as the token lives. Direct uploads need an account
    key, from which a SAS for one blob is signed.

    Azure SAS URLs can be given to clients for a specific blob, which covers this
    service's read URLs and single-request direct uploads. They are not identical
    to S3 request presigning: this service does not currently support
    block-level/per-part upload signing, resumable uploads, or Azure AD/user
    delegation SAS generation.

    For browser direct uploads, configure CORS on the storage account to allow your
    application origin, the `PUT`/`OPTIONS` methods, and the request headers of
    the target, `x-ms-blob-type`, `x-ms-blob-content-type` and `content-md5`,
    and `x-ms-blob-cache-control` when the service has a `:cache_control`.

    A declared MD5 guards the transfer of a direct upload. When the upload
    is attached, a blob that is not a block blob, or that a copy created,
    is refused, as was run against Azurite. A declared MD5 may not hold a
    client that means to store other bytes than it declared: on Azurite
    `Put Blob From URL` stored the MD5 of the bytes it copied and was
    refused at the attach, but it was not run against Azure. See
    `direct_upload/3`.

    ## Limits

    Uploads use a single `Put Blob` request, which Azure caps at 5,000 MiB per
    request and recommends keeping under 256 MiB. Block-based uploads
    (`Put Block` / `Put Block List`) for larger or resumable uploads are tracked
    on the roadmap.

    ## Capabilities

    `:direct_upload`, `:logical_checksum`, `:range` and `:url`. `stream/3`
    reads the blob as the stream is consumed, a chunk at
    a time, and a range with Azure's `x-ms-range` header. Not
    `:direct_upload` when a SAS token is configured, by `:sas_token` or the
    environment variable `:sas_token_env` names.

    `:url_disposition` with `presigned: true` and no configured SAS token,
    so that the service signs each URL: the disposition, the filename and
    the content type of the `AshStorage.Service.UrlOptions` go into the SAS
    as `rscd` and `rsct`, which Azure returns as the response's headers.
    `rscd` is what `AshStorage.Service.UrlOptions.content_disposition/1`
    gives, as `AshStorage.Plug.Blobs` sends it. A configured SAS token
    cannot carry them, and an unsigned URL neither.
    Missing credentials for a SAS URL are `AshStorage.Error.Invalid`.

    ## Reads

    A read holds one connection of a pool apart from the service's other
    requests until it is read to the end, halted, or left for 60 seconds
    without a chunk taken. The pool has `:read_pool_size` connections and
    is shared by the services with the same size that talk to the same
    endpoint: every container of an account. Whole reads go through it
    too: `AshStorage.Operations.download/2`, analyzers and variants. Each
    distinct `:read_pool_size` starts a pool that is not stopped while the
    application runs, so a size that comes from `:tenant_opts` should take
    few values; tenants with the same size share a pool. A read that finds
    no connection free within `:read_pool_timeout` is
    `AshStorage.Error.Unavailable` with the reason `:pool_timeout`;
    uploads, `head/2` and deletes are not held up by reads. A stream can be
    read once: a second read raises `AshStorage.Error.Unavailable` with the
    reason `:closed`, as does a read after the 60 seconds. A server that
    answers a range with the whole blob gives
    `AshStorage.Error.Unavailable` with the reason `:range_ignored`. Run
    with Req 0.7.5 and Finch 0.25.0 against Azurite, over plain HTTP.
    """

    use AshStorage.Service

    alias AshStorage.Error
    alias AshStorage.Service.{HttpErrors, HttpStream}

    @default_account_key_env "AZURE_STORAGE_ACCOUNT_KEY"
    @default_sas_token_env "AZURE_STORAGE_SAS_TOKEN"
    @default_service_version "2020-12-06"

    @impl true
    def capabilities(%AshStorage.Service.Context{service_opts: opts}) do
      cond do
        resolve_sas_token(opts) != :error ->
          [:logical_checksum, :range, :url]

        Keyword.get(opts, :presigned, false) ->
          [:direct_upload, :logical_checksum, :range, :url, :url_disposition]

        true ->
          [:direct_upload, :logical_checksum, :range, :url]
      end
    end

    # The options the service no longer reads, and why
    @removed_options [
      decode_body: "a read always gets the stored bytes",
      direct_upload_expires_in:
        "a direct upload's target lives as long as `:upload_expires_in` of " <>
          "`AshStorage.Operations.prepare_direct_upload/3` says, 900 seconds by default"
    ]

    @impl true
    def validate_options(%AshStorage.Service.Context{service_opts: opts}, _definitions) do
      removed =
        for {option, reason} <- @removed_options, Keyword.has_key?(opts, option) do
          "is defined with `#{inspect(option)}`, which #{inspect(__MODULE__)} " <>
            "no longer reads: #{reason}. Remove the option."
        end

      problems =
        public_base_url_problems(opts) ++
          HttpStream.cache_control_problems(opts) ++ HttpStream.read_pool_problems(opts)

      case removed ++ problems do
        [] -> :ok
        problems -> {:error, problems}
      end
    end

    defp public_base_url_problems(opts) do
      if base_url?(Keyword.get(opts, :public_base_url)),
        do: [],
        else: ["is defined with `:public_base_url` that is not an http or https URL"]
    end

    # A key is added to the end, so a query or a fragment has no place in it
    defp base_url?(value) when value in [nil, ""], do: true

    defp base_url?(value) when is_binary(value) do
      case URI.new(value) do
        {:ok, %URI{scheme: scheme, host: host, query: nil, fragment: nil}} ->
          scheme in ["http", "https"] and host not in [nil, ""]

        _ ->
          false
      end
    end

    defp base_url?(_value), do: false

    @impl true
    def upload(key, %AshStorage.Service.Source{} = source, %AshStorage.Service.Context{} = ctx) do
      full_key = prefixed_key(key, ctx)

      # Azure's `Put Blob` rejects Transfer-Encoding: chunked, which Req+Finch
      # emit for any non-iodata body, so the body goes out as one binary with
      # a fixed Content-Length. Single-shot Put Blob only. Block uploads (Put Block / Put Block List)
      # need per-block Content-MD5 + persisted x-ms-blob-content-md5 on the
      # assembly call; see documentation/topics/checksum-verification.md.
      data = AshStorage.Service.Source.binary(source)
      # Azure checks a body against an MD5 only, so the bytes read are
      # checked against the source's SHA-256 here, and the MD5 of those
      # bytes goes with them
      {:md5, md5} = AshStorage.Service.Source.checksum(source, :md5)

      with :ok <- check_source(data, source, ctx, key),
           {:ok, url} <-
             signed_url(full_key, ctx, :upload, key, permissions: "cw", expires_in: 900) do
        headers =
          ctx
          |> base_headers()
          |> Map.put("x-ms-blob-type", "BlockBlob")
          |> maybe_put("content-type", content_type(source, ctx))
          |> Map.put("content-md5", md5)
          # Persist MD5 as a blob property so that `head/2` reports it
          |> Map.put("x-ms-blob-content-md5", md5)
          |> put_cache_control(ctx)

        case Req.put(url, body: data, headers: headers) do
          {:ok, %{status: status}} when status in 200..299 ->
            {:ok, %{}}

          {:ok, response} ->
            {:error,
             response_error(ctx, :upload, key, response,
               algorithm: :md5,
               expected: md5
             )}

          {:error, exception} ->
            {:error, HttpErrors.from_transport(ctx.service, :upload, key, exception)}
        end
      end
    end

    defp put_cache_control(headers, ctx),
      do:
        maybe_put(
          headers,
          "x-ms-blob-cache-control",
          Keyword.get(ctx.service_opts, :cache_control)
        )

    # Azure stores the blob with the type of the request, and as
    # `application/octet-stream` without one
    defp content_type(%{content_type: type}, _ctx) when is_binary(type) and type != "", do: type
    defp content_type(_source, ctx), do: Keyword.get(ctx.service_opts, :content_type)

    # The body is read as the stream is consumed, one chunk for each demand.
    # A range is Azure's `x-ms-range` header.
    @impl true
    def stream(key, %AshStorage.Service.Context{} = ctx, opts) do
      full_key = prefixed_key(key, ctx)
      range = Keyword.get(opts, :range)

      headers =
        if range,
          do: Map.put(base_headers(ctx), "x-ms-range", HttpStream.bytes(range)),
          else: base_headers(ctx)

      with {:ok, {size, timeout}} <- read_pool(ctx, key),
           {:ok, url} <-
             signed_url(full_key, ctx, :stream, key, permissions: "r", expires_in: 900) do
        [method: :get, url: url, headers: headers, finch: HttpStream.read_pool(size, timeout)]
        |> Req.new()
        |> HttpStream.open(
          service: ctx.service,
          key: key,
          range: range,
          error: &response_error(ctx, :stream, key, &1)
        )
      end
    end

    @impl true
    def delete(key, %AshStorage.Service.Context{} = ctx) do
      full_key = prefixed_key(key, ctx)

      with {:ok, url} <-
             signed_url(full_key, ctx, :delete, key, permissions: "d", expires_in: 900) do
        case Req.delete(url, headers: base_headers(ctx)) do
          {:ok, %{status: status}} when status in [200, 202, 204] ->
            :ok

          {:ok, %{status: 404}} ->
            :ok

          {:ok, response} ->
            {:error, response_error(ctx, :delete, key, response)}

          {:error, exception} ->
            {:error, HttpErrors.from_transport(ctx.service, :delete, key, exception)}
        end
      end
    end

    @impl true
    def head(key, %AshStorage.Service.Context{} = ctx) do
      full_key = prefixed_key(key, ctx)

      with {:ok, url} <- signed_url(full_key, ctx, :head, key, permissions: "r", expires_in: 900) do
        case Req.head(url, headers: base_headers(ctx)) do
          {:ok, %{status: 200, headers: headers}} ->
            # Azure's ETag is opaque (timestamp/version), not the body's MD5
            head =
              %{
                byte_size: parse_int(header(headers, ["content-length"])),
                checksum: head_md5(header(headers, ["content-md5"])),
                content_type: header(headers, ["content-type"])
              }

            {:ok,
             head
             |> put_copy(header(headers, ["x-ms-copy-id"]))
             |> put_blob_type(header(headers, ["x-ms-blob-type"]))}

          {:ok, response} ->
            {:error, response_error(ctx, :head, key, response)}

          {:error, exception} ->
            {:error, HttpErrors.from_transport(ctx.service, :head, key, exception)}
        end
      end
    end

    @impl true
    def url(
          key,
          %AshStorage.Service.Context{} = ctx,
          %AshStorage.Service.UrlOptions{} = options
        ) do
      full_key = prefixed_key(key, ctx)
      presigned? = Keyword.get(ctx.service_opts, :presigned, false)

      cond do
        # A configured SAS token lives as it was made: a URL with it would
        # outlive a limit, so none is given
        presigned? and options.expires_in != nil and
            resolve_sas_token(ctx.service_opts) != :error ->
          {:error,
           %Error.Unsupported{
             service: ctx.service,
             operation: :url,
             key: key,
             reason: :expires_in_with_sas_token
           }}

        presigned? ->
          presigned_url(full_key, ctx, key, options)

        true ->
          {:ok, public_url(full_key, ctx)}
      end
    end

    defp public_url(full_key, ctx) do
      case Keyword.get(ctx.service_opts, :public_base_url) do
        base_url when base_url in [nil, ""] ->
          blob_url(full_key, ctx)

        base_url ->
          "#{String.trim_trailing(base_url, "/")}/#{encode_blob_path(full_key)}"
      end
    end

    defp presigned_url(full_key, ctx, key, options) do
      signed_url(full_key, ctx, :url, key,
        permissions: "r",
        expires_in:
          AshStorage.Service.UrlOptions.lifetime(
            options,
            Keyword.get(ctx.service_opts, :expires_in, 3600)
          ),
        response_headers: response_headers(url_opts(ctx.service_opts, options))
      )
    end

    # A value of the URL options wins over the option of the same name; with
    # no disposition they are hints, and the options stay as configured
    defp url_opts(opts, %{disposition: nil}), do: opts

    defp url_opts(opts, options) do
      opts
      |> Keyword.delete(:content_disposition)
      |> Keyword.put(:disposition, options.disposition)
      |> maybe_put_opt(:filename, options.filename)
      |> maybe_put_opt(:content_type, options.content_type)
    end

    defp maybe_put_opt(opts, _key, nil), do: opts
    defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

    @doc """
    A SAS-signed `PUT` URL for a direct client-side upload, valid for the
    request's `:expires_in` seconds.

    The SAS is signed for one blob with create permission only (`sp=c`),
    for a single `Put Blob` request; a client that uploads in blocks is not
    served by it. The target's headers, which the client sends as they are
    given: `x-ms-blob-type: BlockBlob`, `x-ms-blob-content-type` with the
    declared type, for a declared MD5 `content-md5`, which Azure checks
    the body against, and `x-ms-blob-cache-control` with the service's
    `:cache_control`. The SAS binds neither the size nor the type: what the
    client sends is stored, and the attach compares it with what was
    declared. A declared MD5 is also compared with the blob's `Content-MD5`
    property when the upload is attached, and the target's
    `:checksum_algorithm` is then `:md5`. `head/2` reports a page or an
    append blob, and a blob that a copy created (it carries
    `x-ms-copy-id`), as not what a target stores, and the attach refuses
    it: the creator of such a blob can give it a `Content-MD5` property
    that is not the MD5 of its bytes. A declared SHA-256 is not accepted.

    A declared MD5 guards the transfer. It may not hold a client that means
    to store other bytes than it declared: whether `Put Blob From URL` with
    this SAS can store a block blob, not marked as a copy, under a
    `Content-MD5` the client chose could not be shown on the emulator.

    Run against Azurite, the Azure Storage emulator, and not against Azure:
    with this SAS, `Put Block List`, a second `Put Blob` to the same blob
    and setting the blob's properties are refused; a page or an append
    blob, and a copy of a blob whose `Content-MD5` property was set to the
    declared MD5, can be created with it, and are refused at the attach.

    The target expires when the SAS does. With a configured SAS token the
    service does not grant `:direct_upload`, and this returns
    `AshStorage.Error.Unsupported`: the target would carry the token.
    """
    @impl true
    def direct_upload(
          key,
          %AshStorage.Service.Context{} = ctx,
          %AshStorage.DirectUpload.Request{} = request
        ) do
      full_key = prefixed_key(key, ctx)

      with :ok <- no_configured_sas_token(ctx, key),
           {:ok, url} <-
             signed_url(full_key, ctx, :direct_upload, key,
               permissions: "c",
               expires_in: request.expires_in || 900
             ) do
        headers =
          %{"x-ms-blob-type" => "BlockBlob"}
          |> maybe_put("x-ms-blob-content-type", request.content_type)
          |> maybe_put("content-md5", declared_md5(request.checksum))
          |> put_cache_control(ctx)

        {:ok,
         %AshStorage.DirectUpload.Target{
           url: url,
           method: :put,
           headers: headers,
           expires_at: sas_expiry(url),
           checksum_algorithm: if(match?({:md5, _}, request.checksum), do: :md5)
         }}
      end
    end

    defp no_configured_sas_token(ctx, key) do
      case resolve_sas_token(ctx.service_opts) do
        :error ->
          :ok

        {:ok, _token} ->
          {:error,
           %Error.Unsupported{
             service: ctx.service,
             operation: :direct_upload,
             key: key,
             capability: :direct_upload,
             reason: :sas_token_configured
           }}
      end
    end

    defp declared_md5({:md5, md5}), do: md5
    defp declared_md5(_checksum), do: nil

    # -- Private helpers --

    defp check_source(data, %AshStorage.Service.Source{checksum: {:sha256, expected}}, ctx, key) do
      case :sha256 |> :crypto.hash(data) |> Base.encode64() do
        ^expected ->
          :ok

        actual ->
          {:error,
           %Error.ChecksumMismatch{
             service: ctx.service,
             operation: :upload,
             key: key,
             algorithm: :sha256,
             expected: expected,
             actual: actual
           }}
      end
    end

    # The `se` of a SAS URL, or `nil` when it has none that reads as a time
    defp sas_expiry(url) do
      with %URI{query: query} when is_binary(query) <- URI.parse(url),
           %{"se" => se} <- URI.decode_query(query),
           {:ok, expires_at, _offset} <- DateTime.from_iso8601(se) do
        expires_at
      else
        _ -> nil
      end
    end

    # A target stores a block blob by `Put Blob`; a blob of another type, or
    # one that a copy created, is not what a target stores. The type is
    # reported first. Either can carry a `Content-MD5` property that its
    # creator set. The copy's source is not reported: its URL may carry a SAS
    # token.
    defp put_blob_type(head, type) when type in [nil, "BlockBlob"], do: head
    defp put_blob_type(head, type), do: Map.put(head, :mismatch, {:blob_type, "BlockBlob", type})

    defp put_copy(head, copy_id) when copy_id in [nil, ""], do: head
    defp put_copy(head, copy_id), do: Map.put(head, :mismatch, {:copy_id, nil, copy_id})

    defp head_md5(value) when is_binary(value) and value != "", do: {:md5, value}
    defp head_md5(_value), do: nil

    # The code Azure gives in `x-ms-error-code`, else in the XML body
    defp read_pool(ctx, key) do
      case HttpStream.read_pool_options(ctx.service_opts) do
        {:ok, pool} ->
          {:ok, pool}

        {:error, reason} ->
          {:error,
           %Error.Invalid{service: ctx.service, operation: :stream, key: key, reason: reason}}
      end
    end

    defp response_error(ctx, operation, key, %{status: status} = response, checksum \\ []) do
      code =
        header(Map.get(response, :headers, %{}), ["x-ms-error-code"]) ||
          HttpErrors.xml_code(Map.get(response, :body))

      HttpErrors.from_status(ctx.service, operation, key, status, code, ["Md5Mismatch"], checksum)
    end

    # A signed URL for a callback, or the error the callback returns when the
    # credentials do not give one
    defp signed_url(full_key, ctx, operation, key, opts) do
      case signed_blob_url(full_key, ctx, opts) do
        {:ok, url} ->
          {:ok, url}

        {:error, {:sas_missing_permissions, details}} ->
          {:error,
           %Error.Invalid{
             service: ctx.service,
             operation: operation,
             key: key,
             reason: {:sas_missing_permissions, details}
           }}

        {:error, reason} ->
          {:error,
           %Error.Invalid{service: ctx.service, operation: operation, key: key, reason: reason}}
      end
    end

    defp header(headers, names) do
      Enum.find_value(names, fn name ->
        case Map.get(headers, name) do
          [value | _] -> value
          _ -> nil
        end
      end)
    end

    defp parse_int(nil), do: nil

    defp parse_int(value) do
      case Integer.parse(value) do
        {n, _} -> n
        :error -> nil
      end
    end

    defp signed_blob_url(key, %AshStorage.Service.Context{} = ctx, opts) do
      base_url = blob_url(key, ctx)

      case resolve_sas_token(ctx.service_opts) do
        {:ok, token} ->
          with :ok <- check_sas_permissions(token, Keyword.get(opts, :permissions)) do
            {:ok, append_query(base_url, token)}
          end

        :error ->
          case generate_sas_query(key, ctx, opts) do
            {:ok, query} -> {:ok, append_query(base_url, query)}
            {:error, reason} -> {:error, reason}
          end
      end
    end

    # A configured SAS token is reused for every operation, so it must already
    # grant the permissions each operation needs. Parse the `sp` field and fail
    # fast when a required permission is missing. When the token has no `sp`
    # parameter, fall through and let Azure return its own error.
    defp check_sas_permissions(_token, nil), do: :ok
    defp check_sas_permissions(_token, ""), do: :ok

    defp check_sas_permissions(token, required) do
      case sas_granted_permissions(token) do
        {:ok, granted} ->
          missing =
            required
            |> String.graphemes()
            |> Enum.uniq()
            |> Enum.reject(&String.contains?(granted, &1))

          case missing do
            [] ->
              :ok

            _ ->
              {:error,
               {:sas_missing_permissions,
                required: required, granted: granted, missing: Enum.join(missing)}}
          end

        :error ->
          :ok
      end
    end

    defp sas_granted_permissions(token) do
      case token |> URI.decode_query() |> Map.get("sp") do
        nil -> :error
        "" -> :error
        sp -> {:ok, sp}
      end
    end

    defp generate_sas_query(key, %AshStorage.Service.Context{} = ctx, opts) do
      service_opts = ctx.service_opts
      account = Keyword.fetch!(service_opts, :account)
      container = Keyword.fetch!(service_opts, :container)

      with {:ok, account_key} <- resolve_account_key(service_opts) do
        permissions = Keyword.fetch!(opts, :permissions)
        version = service_version(service_opts)
        resource = Keyword.get(opts, :resource, "b")
        start_time = opts |> Keyword.get(:starts_at) |> format_time()
        expiry_time = opts |> expiry_time(service_opts) |> format_time()
        protocol = signed_protocol(service_opts)
        response_headers = Keyword.get(opts, :response_headers, %{})
        canonicalized_resource = "/blob/#{account}/#{container}/#{key}"

        string_to_sign =
          [
            permissions,
            start_time,
            expiry_time,
            canonicalized_resource,
            "",
            "",
            protocol,
            version,
            resource,
            "",
            "",
            Map.get(response_headers, "rscc", ""),
            Map.get(response_headers, "rscd", ""),
            Map.get(response_headers, "rsce", ""),
            Map.get(response_headers, "rscl", ""),
            Map.get(response_headers, "rsct", "")
          ]
          |> Enum.join("\n")

        signature =
          :crypto.mac(:hmac, :sha256, account_key, string_to_sign)
          |> Base.encode64()

        query =
          %{
            "sv" => version,
            "spr" => protocol,
            "se" => expiry_time,
            "sr" => resource,
            "sp" => permissions,
            "sig" => signature
          }
          |> maybe_put("st", start_time)
          |> put_response_header_params(response_headers)
          |> URI.encode_query()

        {:ok, query}
      end
    end

    defp blob_url(key, %AshStorage.Service.Context{} = ctx) do
      opts = ctx.service_opts
      container = Keyword.fetch!(opts, :container)

      "#{endpoint_url(opts)}/#{encode_path_segment(container)}/#{encode_blob_path(key)}"
    end

    defp endpoint_url(opts) do
      account = Keyword.fetch!(opts, :account)

      opts
      |> Keyword.get(:endpoint_url, "https://#{account}.blob.core.windows.net")
      |> String.trim_trailing("/")
    end

    defp prefixed_key(key, %AshStorage.Service.Context{} = ctx) do
      case Keyword.get(ctx.service_opts, :prefix) do
        nil -> key
        "" -> key
        prefix -> "#{prefix}#{key}"
      end
    end

    defp base_headers(%AshStorage.Service.Context{} = ctx) do
      %{"x-ms-version" => service_version(ctx.service_opts)}
    end

    defp service_version(opts) do
      Keyword.get(opts, :service_version, @default_service_version)
    end

    defp signed_protocol(opts) do
      Keyword.get(opts, :signed_protocol) ||
        if String.starts_with?(endpoint_url(opts), "http://") do
          "https,http"
        else
          "https"
        end
    end

    defp resolve_account_key(opts) do
      key =
        Keyword.get(opts, :account_key) ||
          opts
          |> Keyword.get(:account_key_env, @default_account_key_env)
          |> System.get_env()

      case key do
        nil ->
          {:error, :missing_credentials}

        "" ->
          {:error, :missing_credentials}

        key ->
          case Base.decode64(key) do
            {:ok, decoded} -> {:ok, decoded}
            :error -> {:error, :invalid_account_key}
          end
      end
    end

    defp resolve_sas_token(opts) do
      token =
        Keyword.get(opts, :sas_token) ||
          opts
          |> Keyword.get(:sas_token_env, @default_sas_token_env)
          |> System.get_env()

      case token do
        nil ->
          :error

        "" ->
          :error

        token ->
          case normalize_sas_token(token) do
            "" -> :error
            token -> {:ok, token}
          end
      end
    end

    defp normalize_sas_token(token) do
      token
      |> String.trim()
      |> String.trim_leading("?")
    end

    defp append_query(url, ""), do: url

    defp append_query(url, query) do
      separator = if String.contains?(url, "?"), do: "&", else: "?"
      "#{url}#{separator}#{normalize_sas_token(query)}"
    end

    defp expiry_time(opts, service_opts) do
      case Keyword.get(opts, :expires_at) do
        nil ->
          expires_in =
            Keyword.get(opts, :expires_in, Keyword.get(service_opts, :expires_in, 3600))

          DateTime.utc_now() |> DateTime.add(expires_in, :second)

        expires_at ->
          expires_at
      end
    end

    defp format_time(nil), do: ""

    defp format_time(%DateTime{} = datetime) do
      datetime
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()
    end

    defp format_time(%NaiveDateTime{} = datetime) do
      datetime
      |> DateTime.from_naive!("Etc/UTC")
      |> format_time()
    end

    defp format_time(value) when is_binary(value), do: value

    defp response_headers(opts) do
      %{}
      |> maybe_put("rscc", Keyword.get(opts, :cache_control))
      |> maybe_put("rscd", content_disposition(opts))
      |> maybe_put("rsce", Keyword.get(opts, :content_encoding))
      |> maybe_put("rscl", Keyword.get(opts, :content_language))
      |> maybe_put("rsct", Keyword.get(opts, :content_type))
    end

    # A configured `:content_disposition` is sent as it is written. A
    # disposition, from the URL options or the service's options, is built
    # as `AshStorage.Plug.Blobs` and S3 build it, so that a file downloads
    # under the same name whichever way it is served
    defp content_disposition(opts) do
      Keyword.get(opts, :content_disposition) ||
        case Keyword.get(opts, :disposition) do
          nil ->
            nil

          disposition ->
            AshStorage.Service.UrlOptions.content_disposition(%AshStorage.Service.UrlOptions{
              disposition: disposition_type(disposition),
              filename: opts |> Keyword.get(:filename) |> filename()
            })
        end
    end

    defp disposition_type(disposition) when disposition in [:inline, "inline"], do: :inline

    defp disposition_type(disposition) when disposition in [:attachment, "attachment"],
      do: :attachment

    defp disposition_type(other) do
      raise ArgumentError,
            "AshStorage.Service.AzureBlob: :disposition must be :inline or :attachment, " <>
              "got: #{inspect(other)}"
    end

    defp filename(nil), do: nil
    defp filename(filename), do: to_string(filename)

    defp put_response_header_params(query, response_headers) do
      Enum.reduce(response_headers, query, fn {name, value}, acc ->
        maybe_put(acc, name, value)
      end)
    end

    defp maybe_put(collection, _key, nil), do: collection
    defp maybe_put(collection, _key, ""), do: collection
    defp maybe_put(collection, key, value), do: Map.put(collection, key, value)

    defp encode_blob_path(key) do
      key
      |> String.split("/")
      |> Enum.map_join("/", &encode_path_segment/1)
    end

    defp encode_path_segment(segment) do
      URI.encode(segment, &URI.char_unreserved?/1)
    end
  end
end
