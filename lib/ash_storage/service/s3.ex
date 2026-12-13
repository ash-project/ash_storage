if Code.ensure_loaded?(ReqS3) do
  defmodule AshStorage.Service.S3 do
    @moduledoc """
    A storage service for Amazon S3 and S3-compatible services.

    Uses `req` with `req_s3` for HTTP operations and presigned URLs.

    ## Configuration

        services do
          service :primary,
                  {AshStorage.Service.S3,
                   bucket: "my-bucket",
                   region: "us-east-1",
                   access_key_id_env: "MY_APP_AWS_ACCESS_KEY_ID",
                   secret_access_key_env: "MY_APP_AWS_SECRET_ACCESS_KEY"}
        end

    A blob's row holds only the name of its service, so every call, an
    upload or a purge that starts from the row, uses the definition as it is
    configured then. Prefer `:access_key_id_env` / `:secret_access_key_env`
    over literal secrets in source; literal `:access_key_id` and
    `:secret_access_key` values, set in `config/runtime.exs` for example, work
    for every call as well.

    ## Options

    - `:bucket` - (required) the S3 bucket name
    - `:region` - AWS region (default: `"us-east-1"`)
    - `:access_key_id` - AWS access key ID. Falls back to the environment
      variable named by `:access_key_id_env`
    - `:access_key_id_env` - environment variable to read the access key ID
      from (default: `"AWS_ACCESS_KEY_ID"`)
    - `:secret_access_key` - AWS secret access key. Falls back to the
      environment variable named by `:secret_access_key_env`
    - `:secret_access_key_env` - environment variable to read the secret
      access key from (default: `"AWS_SECRET_ACCESS_KEY"`)
    - `:endpoint_url` - custom endpoint URL for S3-compatible services (e.g. MinIO, Tigris)
    - `:public_base_url` - base URL for file URLs, such as a CDN or custom
      domain. The bucket name is not added. Not used for presigned URLs
    - `:prefix` - optional key prefix (e.g. `"uploads/"`)
    - `:decode_body` - opt back into Req's content-type response decoding on
      `download/2`. Defaults to `false`; see the `AshStorage.Service`
      `download/2` callback docs for the raw-bytes contract.

    """

    @behaviour AshStorage.Service

    alias AshStorage.Error
    alias AshStorage.Service.HttpErrors

    # The codes with which S3 refuses a body that does not match the checksum
    # sent with it
    @checksum_codes ["BadDigest", "InvalidDigest", "XAmzContentSHA256Mismatch"]

    @default_access_key_id_env "AWS_ACCESS_KEY_ID"
    @default_secret_access_key_env "AWS_SECRET_ACCESS_KEY"

    @impl true
    def upload(key, data, %AshStorage.Service.Context{} = ctx) do
      full_key = prefixed_key(key, ctx)
      # Single-PUT only. Multipart uploads need per-part Content-MD5 and a
      # different completion check; see documentation/topics/checksum-verification.md.
      put_opts =
        [url: "/#{full_key}", body: data]
        |> maybe_put_content_md5(ctx, data)
        |> maybe_put_content_type(ctx)

      with {:ok, request} <- req(ctx, :upload, key) do
        case Req.put(request, put_opts) do
          {:ok, %{status: status}} when status in 200..299 ->
            :ok

          {:ok, %{status: status, body: body}} ->
            {:error,
             HttpErrors.from_status(
               ctx.service,
               :upload,
               key,
               status,
               HttpErrors.xml_code(body),
               @checksum_codes,
               algorithm: :md5,
               expected: ctx.expected_md5
             )}

          {:error, exception} ->
            {:error, HttpErrors.from_transport(ctx.service, :upload, key, exception)}
        end
      end
    end

    @impl true
    def download(key, %AshStorage.Service.Context{} = ctx) do
      full_key = prefixed_key(key, ctx)

      decode_body? = Keyword.get(ctx.service_opts, :decode_body, false)

      with {:ok, request} <- req(ctx, :download, key),
           {:ok, %{status: 200, body: body}} <-
             Req.get(request, url: "/#{full_key}", decode_body: decode_body?),
           :ok <- verify_md5(body, ctx, key) do
        {:ok, body}
      else
        {:ok, %{status: status, body: body}} ->
          {:error,
           HttpErrors.from_status(ctx.service, :download, key, status, HttpErrors.xml_code(body))}

        {:error, %{__exception__: true} = error} ->
          {:error, transport_or_error(ctx, :download, key, error)}
      end
    end

    @impl true
    def delete(key, %AshStorage.Service.Context{} = ctx) do
      full_key = prefixed_key(key, ctx)

      with {:ok, request} <- req(ctx, :delete, key) do
        case Req.delete(request, url: "/#{full_key}") do
          {:ok, %{status: status}} when status in [200, 204] ->
            :ok

          {:ok, %{status: 404}} ->
            :ok

          {:ok, %{status: status, body: body}} ->
            {:error,
             HttpErrors.from_status(ctx.service, :delete, key, status, HttpErrors.xml_code(body))}

          {:error, exception} ->
            {:error, HttpErrors.from_transport(ctx.service, :delete, key, exception)}
        end
      end
    end

    @impl true
    def exists?(key, %AshStorage.Service.Context{} = ctx) do
      full_key = prefixed_key(key, ctx)

      with {:ok, request} <- req(ctx, :exists?, key) do
        case Req.head(request, url: "/#{full_key}") do
          {:ok, %{status: 200}} ->
            {:ok, true}

          {:ok, %{status: 404}} ->
            {:ok, false}

          {:ok, %{status: status}} ->
            {:error, HttpErrors.from_status(ctx.service, :exists?, key, status, nil)}

          {:error, exception} ->
            {:error, HttpErrors.from_transport(ctx.service, :exists?, key, exception)}
        end
      end
    end

    @impl true
    def head(key, %AshStorage.Service.Context{} = ctx) do
      full_key = prefixed_key(key, ctx)

      with {:ok, request} <- req(ctx, :head, key) do
        case Req.head(request, url: "/#{full_key}") do
          {:ok, %{status: 200, headers: headers}} ->
            etag = headers |> header(["etag"]) |> unquote_etag()

            {:ok,
             %{
               etag: etag,
               content_md5: etag_to_md5(etag),
               byte_size: parse_int(header(headers, ["content-length"]))
             }}

          {:ok, %{status: status}} ->
            {:error, HttpErrors.from_status(ctx.service, :head, key, status, nil)}

          {:error, exception} ->
            {:error, HttpErrors.from_transport(ctx.service, :head, key, exception)}
        end
      end
    end

    @impl true
    def url(key, %AshStorage.Service.Context{} = ctx) do
      opts = ctx.service_opts
      full_key = prefixed_key(key, ctx)

      if Keyword.get(opts, :presigned, false) do
        case resolve_credentials(opts) do
          {:ok, {access_key_id, secret_access_key}} ->
            presign_opts =
              [
                bucket: Keyword.fetch!(opts, :bucket),
                key: full_key,
                region: Keyword.get(opts, :region, "us-east-1"),
                access_key_id: access_key_id,
                secret_access_key: secret_access_key
              ]
              |> maybe_put(:endpoint_url, Keyword.get(opts, :endpoint_url))
              |> maybe_put(:expires, Keyword.get(opts, :expires_in))

            ReqS3.presign_url(presign_opts)

          {:error, reason} ->
            raise ArgumentError, "could not generate S3 presigned URL: #{inspect(reason)}"
        end
      else
        case Keyword.get(opts, :public_base_url) do
          base_url when base_url in [nil, ""] ->
            bucket = Keyword.fetch!(opts, :bucket)
            endpoint = endpoint_url(opts)
            "#{endpoint}/#{bucket}/#{full_key}"

          base_url ->
            "#{String.trim_trailing(base_url, "/")}/#{full_key}"
        end
      end
    end

    @doc """
    Generate a presigned URL or form for direct client-side upload.

    By default, generates a presigned PUT URL (`:method` option defaults to `:put`).
    Set `method: :post` in service_opts to use presigned POST forms instead.

    For `:put`, returns `%{url: presigned_url, method: :put}`.
    For `:post`, returns `%{url: form_url, method: :post, fields: [...]}`.

    Note: this currently returns no `:headers`. If you add request headers that
    SigV4 signs (any `x-amz-*` header, e.g. SSE or `x-amz-meta-*`), they must be
    included at presign time — clients sending them post-hoc will get a signature
    mismatch.
    """
    @impl true
    def direct_upload(key, %AshStorage.Service.Context{} = ctx) do
      opts = ctx.service_opts
      full_key = prefixed_key(key, ctx)
      method = Keyword.get(opts, :direct_upload_method, :put)

      with {:ok, {access_key_id, secret_access_key}} <-
             credentials(ctx, :direct_upload, key) do
        presign_base =
          [
            bucket: Keyword.fetch!(opts, :bucket),
            key: full_key,
            region: Keyword.get(opts, :region, "us-east-1"),
            access_key_id: access_key_id,
            secret_access_key: secret_access_key
          ]
          |> maybe_put(:endpoint_url, Keyword.get(opts, :endpoint_url))

        case method do
          :put ->
            url = ReqS3.presign_url(Keyword.put(presign_base, :method, :put))
            {:ok, %{url: url, method: :put}}

          :post ->
            presign_opts =
              presign_base
              |> maybe_put(:content_type, Keyword.get(opts, :content_type))
              |> maybe_put(:max_size, Keyword.get(opts, :max_size))

            form = ReqS3.presign_form(presign_opts)
            {:ok, %{url: form.url, method: :post, fields: form.fields}}
        end
      end
    end

    # -- Private helpers --

    defp req(%AshStorage.Service.Context{} = ctx, operation, key) do
      opts = ctx.service_opts

      with {:ok, {access_key_id, secret_access_key}} <- credentials(ctx, operation, key) do
        bucket = Keyword.fetch!(opts, :bucket)
        endpoint = endpoint_url(opts)

        sigv4_opts = [
          service: :s3,
          region: Keyword.get(opts, :region, "us-east-1"),
          access_key_id: access_key_id,
          secret_access_key: secret_access_key
        ]

        tls_versions =
          Keyword.get(opts, :tls_versions, "tlsv1.2")
          |> String.split(",")
          |> Enum.flat_map(fn version ->
            case String.trim(version) do
              "tlsv1.2" -> [:"tlsv1.2"]
              "tlsv1.3" -> [:"tlsv1.3"]
              _ -> []
            end
          end)

        transport_opts =
          [transport_opts: [versions: tls_versions]]

        {:ok,
         Req.new(
           base_url: "#{endpoint}/#{bucket}",
           aws_sigv4: sigv4_opts,
           retry: :transient,
           connect_options: transport_opts
         )}
      end
    end

    defp endpoint_url(opts) do
      Keyword.get(opts, :endpoint_url) ||
        "https://s3.#{Keyword.get(opts, :region, "us-east-1")}.amazonaws.com"
    end

    defp prefixed_key(key, %AshStorage.Service.Context{} = ctx) do
      case Keyword.get(ctx.service_opts, :prefix) do
        nil -> key
        "" -> key
        prefix -> "#{prefix}#{key}"
      end
    end

    # As `AshStorage.Service.AzureBlob` does it: a raw value in the options wins
    # for this call; otherwise the environment variable the options name, or
    # the AWS default.
    defp resolve_credentials(opts) do
      with {:ok, access_key_id} <-
             resolve_credential(
               opts,
               :access_key_id,
               :access_key_id_env,
               @default_access_key_id_env
             ),
           {:ok, secret_access_key} <-
             resolve_credential(
               opts,
               :secret_access_key,
               :secret_access_key_env,
               @default_secret_access_key_env
             ) do
        {:ok, {access_key_id, secret_access_key}}
      end
    end

    defp credentials(ctx, operation, key) do
      case resolve_credentials(ctx.service_opts) do
        {:ok, credentials} ->
          {:ok, credentials}

        {:error, reason} ->
          {:error,
           %Error.Invalid{service: ctx.service, operation: operation, key: key, reason: reason}}
      end
    end

    defp transport_or_error(_ctx, _operation, _key, %Error.Invalid{} = error), do: error
    defp transport_or_error(_ctx, _operation, _key, %Error.ChecksumMismatch{} = error), do: error

    defp transport_or_error(ctx, operation, key, exception),
      do: HttpErrors.from_transport(ctx.service, operation, key, exception)

    defp resolve_credential(opts, key, env_key, default_env) do
      case Keyword.get(opts, key) || System.get_env(Keyword.get(opts, env_key) || default_env) do
        nil -> {:error, :missing_credentials}
        "" -> {:error, :missing_credentials}
        value -> {:ok, value}
      end
    end

    defp maybe_put(keyword, _key, nil), do: keyword
    defp maybe_put(keyword, key, value), do: Keyword.put(keyword, key, value)

    # Only set Content-MD5 when the body is an in-memory binary or iodata,
    # since the header must hash the exact bytes that go on the wire.
    defp maybe_put_content_md5(put_opts, %{expected_md5: md5}, data)
         when is_binary(md5) and (is_binary(data) or is_list(data)) do
      Keyword.put(put_opts, :headers, [{"content-md5", md5}])
    end

    defp maybe_put_content_md5(put_opts, _ctx, _data), do: put_opts

    # Forward the blob's Content-Type so the stored object reports the
    # right MIME type. Without this S3 records `binary/octet-stream` on
    # every object (the SigV4 default for PUTs with no `Content-Type`
    # header), which makes browsers refuse to render the response as the
    # type the caller intended — most visibly, `<img src>` requests hit
    # Opaque Response Blocking and fail silently.
    #
    # We only set the header when the context actually carries a value,
    # so callers who never set `:content_type` keep the old behaviour.
    defp maybe_put_content_type(put_opts, %{content_type: ct})
         when is_binary(ct) and ct != "" do
      existing = Keyword.get(put_opts, :headers, [])
      Keyword.put(put_opts, :headers, [{"content-type", ct} | existing])
    end

    defp maybe_put_content_type(put_opts, _ctx), do: put_opts

    defp verify_md5(_data, %{expected_md5: nil}, _key), do: :ok

    # sobelow_skip ["Crypto.WeakHash"]
    defp verify_md5(data, %{expected_md5: expected} = ctx, key) do
      case Base.encode64(:erlang.md5(data)) do
        ^expected ->
          :ok

        actual ->
          {:error,
           %Error.ChecksumMismatch{
             service: ctx.service,
             operation: :download,
             key: key,
             algorithm: :md5,
             expected: expected,
             actual: actual
           }}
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

    defp unquote_etag(nil), do: nil
    defp unquote_etag(etag), do: String.trim(etag, "\"")

    # S3 single-PUT ETag is the lowercase 32-hex MD5; multipart ETag has a
    # `-N` suffix and is NOT the body MD5. Re-encode hex as base64 so the
    # value is comparable to `:erlang.md5/1 |> Base.encode64/1`.
    defp etag_to_md5(nil), do: nil

    defp etag_to_md5(etag) do
      case Base.decode16(etag, case: :lower) do
        {:ok, raw} when byte_size(raw) == 16 -> Base.encode64(raw)
        _ -> nil
      end
    end

    defp parse_int(nil), do: nil

    defp parse_int(value) do
      case Integer.parse(value) do
        {n, _} -> n
        :error -> nil
      end
    end
  end
end
