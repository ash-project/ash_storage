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
    - `:endpoint_url` - custom endpoint URL for S3-compatible services (e.g.
      MinIO, Tigris), for requests and for URLs. Falls back to the environment
      variable `AWS_ENDPOINT_URL_S3`, and without it to Amazon S3 in the
      service's region
    - `:public_base_url` - base URL for file URLs, such as a CDN or custom
      domain. The bucket name is not added. Not used for presigned URLs
    - `:prefix` - optional key prefix (e.g. `"uploads/"`)
    - `:cache_control` - a header value, such as
      `"public, max-age=31536000, immutable"`, stored with each object as
      its `Cache-Control`, which S3 sends with the object. `upload/3` sends
      it, and a direct upload's target names it: a presigned `PUT` signs
      the `cache-control` header, and a form has a `Cache-Control` field
      that its policy asks for. A browser that uploads by `PUT` needs the
      header allowed in the bucket's CORS rules. An object stored before the
      option was set keeps what it has. It goes for every file of the
      service, so give public and private files a service each
    - `:read_pool_size` - the most reads of the endpoint open at once, a
      positive integer (default: `50`). See "Reads" below
    - `:read_pool_timeout` - how long a read waits for a connection of the
      read pool, in milliseconds (default: `5000`)

    ## Capabilities

    `:direct_upload`, `:logical_checksum`, `:range` and `:url`. `stream/3`
    reads the object as the stream is consumed, a chunk
    at a time, and a range with S3's `Range` header.

    ## Reads

    A read holds one connection of a pool apart from the service's other
    requests until it is read to the end, halted, or left for 60 seconds
    without a chunk taken. The pool has `:read_pool_size` connections and
    is shared by the services with the same size and TLS options that talk
    to the same endpoint: for S3, every bucket of a region. Whole reads go
    through it too: `AshStorage.Operations.download/2`, analyzers and
    variants. Each distinct `:read_pool_size` and set of TLS options starts
    a pool that is not stopped while the application runs, so a size that
    comes from `:tenant_opts` should take few values; tenants with the same
    size share a pool. A read that finds no connection free within
    `:read_pool_timeout` is `AshStorage.Error.Unavailable` with the reason
    `:pool_timeout`; uploads, `head/2` and deletes are not held up by
    reads. A stream can be read once: a second read raises
    `AshStorage.Error.Unavailable` with the reason `:closed`, as does a
    read after the 60 seconds. A server that answers a range with the whole
    object gives `AshStorage.Error.Unavailable` with the reason
    `:range_ignored`. Run with Req 0.7.5 and Finch 0.25.0 against RustFS,
    over plain HTTP.

    With `presigned: true`, `url/3` returns a presigned `GET` URL, valid
    for `:expires_in` seconds (default: `86400`), or for the `expires_in` of
    the `AshStorage.Service.UrlOptions` when that is shorter, and the
    service grants `:url_disposition`:
    the disposition, the filename and the content type of the
    `AshStorage.Service.UrlOptions` go into the signed query as
    `response-content-disposition` and `response-content-type`, which S3
    returns as the response's headers. Without it `url/3` returns the
    object's plain URL, which carries none of them: the object is served
    with the headers it was stored with. Missing credentials for a
    presigned URL are `AshStorage.Error.Invalid`.
    """

    use AshStorage.Service

    alias AshStorage.Error
    alias AshStorage.Service.{HttpErrors, HttpStream}

    # The codes with which S3 refuses a body that does not match the checksum
    # sent with it
    @checksum_codes ["BadDigest", "InvalidDigest", "XAmzContentSHA256Mismatch"]

    # The lifetime of an upload target when the request names none
    @default_upload_expires_in 900

    # The lifetime of a presigned URL without `:expires_in`
    @default_url_expires_in 86_400

    @default_access_key_id_env "AWS_ACCESS_KEY_ID"
    @default_secret_access_key_env "AWS_SECRET_ACCESS_KEY"

    @impl true
    def capabilities(%AshStorage.Service.Context{service_opts: opts}) do
      if Keyword.get(opts, :presigned, false),
        do: [:direct_upload, :logical_checksum, :range, :url, :url_disposition],
        else: [:direct_upload, :logical_checksum, :range, :url]
    end

    # The options the service no longer reads, and why
    @removed_options [
      decode_body: "a read always gets the stored bytes",
      content_type: "a direct upload's target is signed for the content type the upload declares",
      max_size:
        "a direct upload's target is signed for the size the upload declares, " <>
          "which the attachment's `max_size` limits"
    ]

    @impl true
    def validate_options(%AshStorage.Service.Context{service_opts: opts}, _definitions) do
      removed =
        for {option, reason} <- @removed_options, Keyword.has_key?(opts, option) do
          "is defined with `#{inspect(option)}`, which #{inspect(__MODULE__)} " <>
            "no longer reads: #{reason}. Remove the option."
        end

      problems =
        HttpStream.cache_control_problems(opts) ++ HttpStream.read_pool_problems(opts)

      case removed ++ problems do
        [] -> :ok
        problems -> {:error, problems}
      end
    end

    @impl true
    def upload(key, %AshStorage.Service.Source{} = source, %AshStorage.Service.Context{} = ctx) do
      full_key = prefixed_key(key, ctx)
      data = AshStorage.Service.Source.binary(source)
      {:sha256, sha256} = source.checksum

      # Single-PUT only: S3 checks the body against the SHA-256 and stores it
      # with the object. Multipart uploads need a checksum per part and a
      # different completion check; see documentation/topics/checksum-verification.md.
      put_opts =
        [
          url: "/#{encode_key(full_key)}",
          body: data,
          headers: [{"x-amz-checksum-sha256", sha256}] ++ cache_control_header(ctx.service_opts)
        ]
        |> maybe_put_content_type(source)

      with {:ok, request} <- req(ctx, :upload, key) do
        case Req.put(request, put_opts) do
          {:ok, %{status: status}} when status in 200..299 ->
            {:ok, %{}}

          {:ok, %{status: status, body: body}} ->
            {:error,
             HttpErrors.from_status(
               ctx.service,
               :upload,
               key,
               status,
               HttpErrors.xml_code(body),
               @checksum_codes,
               algorithm: :sha256,
               expected: sha256
             )}

          {:error, exception} ->
            {:error, HttpErrors.from_transport(ctx.service, :upload, key, exception)}
        end
      end
    end

    # The body is read as the stream is consumed, one chunk for each demand.
    # A range is S3's `Range` header.
    @impl true
    def stream(key, %AshStorage.Service.Context{} = ctx, opts) do
      full_key = prefixed_key(key, ctx)
      range = Keyword.get(opts, :range)
      headers = if range, do: [{"range", HttpStream.bytes(range)}], else: []

      with {:ok, pool} <- read_pool(ctx, key),
           {:ok, request} <- req(ctx, :stream, key, pool) do
        request
        |> Req.merge(method: :get, url: "/#{encode_key(full_key)}", headers: headers)
        |> HttpStream.open(
          service: ctx.service,
          key: key,
          range: range,
          error: fn response ->
            HttpErrors.from_status(
              ctx.service,
              :stream,
              key,
              response.status,
              HttpErrors.xml_code(response.body)
            )
          end
        )
      end
    end

    @impl true
    def delete(key, %AshStorage.Service.Context{} = ctx) do
      full_key = prefixed_key(key, ctx)

      with {:ok, request} <- req(ctx, :delete, key) do
        case Req.delete(request, url: "/#{encode_key(full_key)}") do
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
    def head(key, %AshStorage.Service.Context{} = ctx) do
      full_key = prefixed_key(key, ctx)

      with {:ok, request} <- req(ctx, :head, key) do
        # S3 reports the SHA-256 it stored only when asked for it
        case Req.head(request,
               url: "/#{encode_key(full_key)}",
               headers: [{"x-amz-checksum-mode", "ENABLED"}]
             ) do
          {:ok, %{status: 200, headers: headers}} ->
            {:ok,
             %{
               byte_size: parse_int(header(headers, ["content-length"])),
               checksum: head_checksum(headers),
               content_type: header(headers, ["content-type"])
             }}

          {:ok, %{status: status}} ->
            {:error, HttpErrors.from_status(ctx.service, :head, key, status, nil)}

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
      opts = ctx.service_opts
      full_key = prefixed_key(key, ctx)

      if Keyword.get(opts, :presigned, false) do
        with {:ok, {access_key_id, secret_access_key}} <- credentials(ctx, :url, key) do
          presign_opts =
            [
              bucket: Keyword.fetch!(opts, :bucket),
              key: encode_key(full_key),
              region: Keyword.get(opts, :region, "us-east-1"),
              access_key_id: access_key_id,
              secret_access_key: secret_access_key
            ]
            |> maybe_put(:endpoint_url, Keyword.get(opts, :endpoint_url))
            |> Keyword.put(
              :expires,
              AshStorage.Service.UrlOptions.lifetime(
                options,
                Keyword.get(opts, :expires_in, @default_url_expires_in)
              )
            )
            |> put_response_query(options)

          {:ok, ReqS3.presign_url(presign_opts)}
        end
      else
        case Keyword.get(opts, :public_base_url) do
          base_url when base_url in [nil, ""] ->
            bucket = Keyword.fetch!(opts, :bucket)
            endpoint = endpoint_url(opts)
            {:ok, "#{endpoint}/#{bucket}/#{encode_key(full_key)}"}

          base_url ->
            {:ok, "#{String.trim_trailing(base_url, "/")}/#{encode_key(full_key)}"}
        end
      end
    end

    # The response headers S3 returns for a presigned GET, in its signed
    # query. Without a disposition the response carries the headers the
    # object was stored with.
    defp put_response_query(presign_opts, %{disposition: nil}), do: presign_opts

    defp put_response_query(presign_opts, options) do
      disposition = AshStorage.Service.UrlOptions.content_disposition(options)

      query =
        [{"response-content-disposition", disposition}] ++
          if(options.content_type,
            do: [{"response-content-type", options.content_type}],
            else: []
          )

      Keyword.put(presign_opts, :query, query)
    end

    @doc """
    A presigned URL or form for a direct client-side upload, signed for
    what the request declares and valid for its `:expires_in` seconds.

    By default a presigned `PUT` URL. It signs the headers of the target,
    which the client sends as they are given: `content-type` with the
    declared type, `content-length` with the declared size, and for a
    declared checksum `content-md5` (MD5) or `x-amz-checksum-sha256`
    (SHA-256). S3 refuses a request whose signed headers differ, and a body
    that does not match a declared checksum. With the service's
    `:cache_control` it signs `cache-control` too. A browser sets
    `content-length` itself, from the body.

    Set `direct_upload_method: :post` in the service options for a
    presigned `POST` form instead. Its policy holds the key, the declared
    type as `Content-Type`, and a `content-length-range` from the declared
    size to the declared size, and the service's `:cache_control` as
    `Cache-Control`. A declared MD5 is not in the form; it is
    compared with the object's ETag when the upload is attached. A form
    verifies no SHA-256, so a declared SHA-256 is not accepted by `POST`.

    The target's `:checksum_algorithm` names the declared checksum's
    algorithm when the upload is verified against it.
    """
    @impl true
    def direct_upload(
          key,
          %AshStorage.Service.Context{} = ctx,
          %AshStorage.DirectUpload.Request{} = request
        ) do
      opts = ctx.service_opts
      full_key = prefixed_key(key, ctx)
      method = Keyword.get(opts, :direct_upload_method, :put)
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      expires = request.expires_in || @default_upload_expires_in

      with {:ok, {access_key_id, secret_access_key}} <-
             credentials(ctx, :direct_upload, key) do
        signer = %{
          access_key_id: access_key_id,
          secret_access_key: secret_access_key,
          region: Keyword.get(opts, :region, "us-east-1"),
          now: now,
          expires: expires
        }

        case method do
          :put -> put_target(opts, full_key, request, signer)
          :post -> post_target(opts, full_key, request, signer)
        end
      end
    end

    defp put_target(opts, full_key, request, signer) do
      headers =
        [
          {"content-type", request.content_type},
          {"content-length", request.byte_size && Integer.to_string(request.byte_size)}
        ] ++ checksum_header(request.checksum) ++ cache_control_header(opts)

      headers = present(headers)

      url =
        [
          bucket: Keyword.fetch!(opts, :bucket),
          key: encode_key(full_key),
          region: signer.region,
          access_key_id: signer.access_key_id,
          secret_access_key: signer.secret_access_key,
          datetime: signer.now,
          method: :put,
          expires: signer.expires,
          headers: headers
        ]
        |> maybe_put(:endpoint_url, Keyword.get(opts, :endpoint_url))
        |> ReqS3.presign_url()

      {:ok,
       %AshStorage.DirectUpload.Target{
         url: url,
         method: :put,
         headers: Map.new(headers),
         expires_at: DateTime.add(signer.now, signer.expires),
         checksum_algorithm: checksum_algorithm(request.checksum)
       }}
    end

    defp cache_control_header(opts), do: present([{"cache-control", cache_control(opts)}])

    defp cache_control(opts), do: Keyword.get(opts, :cache_control)

    defp present(pairs), do: Enum.reject(pairs, &is_nil(elem(&1, 1)))

    defp checksum_header({:md5, md5}), do: [{"content-md5", md5}]
    defp checksum_header({:sha256, sha256}), do: [{"x-amz-checksum-sha256", sha256}]
    defp checksum_header(nil), do: []

    defp checksum_algorithm({algorithm, _}) when algorithm in [:md5, :sha256], do: algorithm
    defp checksum_algorithm(nil), do: nil

    # The policy of a `POST` form, built here and signed with SigV4: the
    # date of the form is the time of signing, and the policy expires with
    # the target. A form field holds the key as it is.
    defp post_target(opts, full_key, request, signer) do
      bucket = Keyword.fetch!(opts, :bucket)
      datetime = DateTime.to_iso8601(signer.now, :basic)
      date = binary_part(datetime, 0, 8)
      credential = "#{signer.access_key_id}/#{date}/#{signer.region}/s3/aws4_request"
      expires_at = DateTime.add(signer.now, signer.expires)

      amz_fields = [
        {"x-amz-algorithm", "AWS4-HMAC-SHA256"},
        {"x-amz-credential", credential},
        {"x-amz-date", datetime}
      ]

      conditions =
        [%{"bucket" => bucket}, ["eq", "$key", full_key]] ++
          field_condition("Content-Type", request.content_type) ++
          field_condition("Cache-Control", cache_control(opts)) ++
          size_condition(request.byte_size, request.max_size) ++
          Enum.map(amz_fields, fn {name, value} -> %{name => value} end)

      policy =
        %{"expiration" => DateTime.to_iso8601(expires_at), "conditions" => conditions}
        |> Jason.encode!()
        |> Base.encode64()

      fields =
        Map.new(
          [
            {"key", full_key},
            {"policy", policy},
            {"x-amz-signature", sign_policy(policy, date, signer)}
          ] ++
            present([
              {"Content-Type", request.content_type},
              {"Cache-Control", cache_control(opts)}
            ]) ++ amz_fields
        )

      {:ok,
       %AshStorage.DirectUpload.Target{
         url: form_url(opts, bucket),
         method: :post,
         fields: fields,
         expires_at: expires_at,
         checksum_algorithm: if(match?({:md5, _}, request.checksum), do: :md5)
       }}
    end

    defp field_condition(_field, nil), do: []
    defp field_condition(field, value), do: [["eq", "$" <> field, value]]

    defp size_condition(nil, nil), do: []
    defp size_condition(nil, max_size), do: [["content-length-range", 0, max_size]]
    defp size_condition(size, _max_size), do: [["content-length-range", size, size]]

    # SigV4: the signing key is derived from the secret by four HMACs, of
    # the date, the region, the service and the request type, and signs
    # the encoded policy
    defp sign_policy(policy, date, signer) do
      ["AWS4", signer.secret_access_key]
      |> hmac(date)
      |> hmac(signer.region)
      |> hmac("s3")
      |> hmac("aws4_request")
      |> hmac(policy)
      |> Base.encode16(case: :lower)
    end

    defp hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)

    # as the S3 library gives the URL of a form
    defp form_url(opts, bucket) do
      case custom_endpoint_url(opts) do
        nil -> "https://#{bucket}.s3.amazonaws.com"
        endpoint_url -> "#{String.trim_trailing(endpoint_url, "/")}/#{bucket}"
      end
    end

    # -- Private helpers --

    defp read_pool(ctx, key) do
      case HttpStream.read_pool_options(ctx.service_opts) do
        {:ok, pool} ->
          {:ok, pool}

        {:error, reason} ->
          {:error,
           %Error.Invalid{service: ctx.service, operation: :stream, key: key, reason: reason}}
      end
    end

    # A request to the bucket. A read gives its pool, `{size, timeout}`: it
    # is sent on a pool apart from the other requests, with the same TLS
    # options.
    defp req(%AshStorage.Service.Context{} = ctx, operation, key, read_pool \\ nil) do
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

        pool =
          case read_pool do
            nil -> [connect_options: transport_opts]
            {size, timeout} -> [finch: HttpStream.read_pool(size, timeout, transport_opts)]
          end

        {:ok,
         Req.new(
           [base_url: "#{endpoint}/#{bucket}", aws_sigv4: sigv4_opts, retry: :transient] ++
             pool
         )}
      end
    end

    # A key in a URL or a request path, each segment percent-encoded, so that
    # a space, text outside ASCII, `%`, `?` and `#` name the object as they
    # are. The signer decodes the path once and encodes it again.
    defp encode_key(key), do: URI.encode(key, &(&1 == ?/ or URI.char_unreserved?(&1)))

    # The endpoint of requests and plain URLs. `ReqS3` reads the same option
    # and variable for a presigned URL, and without them names the bucket in
    # the host.
    defp endpoint_url(opts) do
      custom_endpoint_url(opts) ||
        "https://s3.#{Keyword.get(opts, :region, "us-east-1")}.amazonaws.com"
    end

    defp custom_endpoint_url(opts) do
      case Keyword.get(opts, :endpoint_url) || System.get_env("AWS_ENDPOINT_URL_S3") do
        "" -> nil
        endpoint_url -> endpoint_url
      end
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

    defp resolve_credential(opts, key, env_key, default_env) do
      case Keyword.get(opts, key) || System.get_env(Keyword.get(opts, env_key) || default_env) do
        nil -> {:error, :missing_credentials}
        "" -> {:error, :missing_credentials}
        value -> {:ok, value}
      end
    end

    defp maybe_put(keyword, _key, nil), do: keyword
    defp maybe_put(keyword, key, value), do: Keyword.put(keyword, key, value)

    # Forward the blob's Content-Type so the stored object reports the
    # right MIME type. Without this S3 records `binary/octet-stream` on
    # every object (the SigV4 default for PUTs with no `Content-Type`
    # header), which makes browsers refuse to render the response as the
    # type the caller intended — most visibly, `<img src>` requests hit
    # Opaque Response Blocking and fail silently.
    #
    # We only set the header when the source carries a value, so callers
    # who never set `:content_type` keep the old behaviour.
    defp maybe_put_content_type(put_opts, %{content_type: ct})
         when is_binary(ct) and ct != "" do
      existing = Keyword.get(put_opts, :headers, [])
      Keyword.put(put_opts, :headers, [{"content-type", ct} | existing])
    end

    defp maybe_put_content_type(put_opts, _ctx), do: put_opts

    defp header(headers, names) do
      Enum.find_value(names, fn name ->
        case Map.get(headers, name) do
          [value | _] -> value
          _ -> nil
        end
      end)
    end

    # The SHA-256 of the whole object when S3 holds one: a multipart
    # object's is a checksum of the parts' checksums, with a `-N` suffix.
    # Else the MD5 of a single-PUT ETag, 32 hex digits; a multipart ETag has
    # a `-N` suffix and is not the body's MD5.
    defp head_checksum(headers) do
      with nil <- headers |> header(["x-amz-checksum-sha256"]) |> whole_sha256() do
        headers |> header(["etag"]) |> etag_to_md5()
      end
    end

    defp whole_sha256(value) when is_binary(value) do
      case Base.decode64(value) do
        {:ok, raw} when byte_size(raw) == 32 -> {:sha256, value}
        _ -> nil
      end
    end

    defp whole_sha256(_value), do: nil

    defp etag_to_md5(nil), do: nil

    defp etag_to_md5(etag) do
      case etag |> String.trim("\"") |> Base.decode16(case: :lower) do
        {:ok, raw} when byte_size(raw) == 16 -> {:md5, Base.encode64(raw)}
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
