defmodule AshStorage.Service.S3Test do
  # Mutates application config and the environment; keep it out of the async pool.
  use ExUnit.Case, async: false

  import AshStorage.Test.CompileError, only: [compile_services: 2, validate_services: 2]
  import AshStorage.Test.Helpers, only: [source: 1, source: 2, read: 3]

  alias AshStorage.Operations
  alias AshStorage.Service.{Context, S3}
  alias AshStorage.Test.{Blob, ConfigurablePost}

  @env ~w(AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_ENDPOINT_URL_S3
          S3_TEST_ACCESS_KEY_ID S3_TEST_SECRET_ACCESS_KEY)

  setup do
    saved = Map.new(@env, &{&1, System.get_env(&1)})
    Enum.each(@env, &System.delete_env/1)

    on_exit(fn ->
      Application.delete_env(:ash_storage, AshStorage.Test.Blob)
      Enum.each(saved, fn {name, value} -> restore_env(name, value) end)
    end)

    :ok
  end

  defp configure!(opts) do
    Application.put_env(:ash_storage, AshStorage.Test.Blob,
      services: [
        configurable: {S3, Keyword.merge([bucket: "test-bucket", region: "us-east-1"], opts)}
      ]
    )
  end

  # The SigV4 presign is computed locally, so no network is involved.
  defp prepare! do
    {:ok, upload} =
      Operations.prepare_direct_upload(ConfigurablePost, :avatar,
        filename: "photo.jpg",
        content_type: "image/jpeg",
        byte_size: 123
      )

    AshStorage.Test.Helpers.prepared_blob!(upload, Blob)
  end

  # What a purge job, an analyzer or a variant has: the row alone
  defp row_service!(row) do
    {:ok, {S3, ctx}} = AshStorage.Pipeline.Service.for_blob(row, %AshStorage.Pipeline.Scope{})
    ctx
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)

  describe "credentials never round-trip onto the blob row" do
    test "a direct-upload preparation stores the service's name and no credential" do
      configure!(
        access_key_id: "AKIAINLINEEXAMPLE",
        secret_access_key: "inline-secret-must-not-persist"
      )

      row = prepare!()

      assert row.service_name == "configurable"
      refute inspect(row) =~ "AKIAINLINEEXAMPLE"
      refute inspect(row) =~ "inline-secret-must-not-persist"
    end

    test "inline credentials carry an operation that starts from the row" do
      configure!(access_key_id: "AKIAINLINE", secret_access_key: "inline")

      row = prepare!()

      assert {:ok, %{url: url}} =
               S3.direct_upload(row.key, row_service!(row), %AshStorage.DirectUpload.Request{})

      assert url =~ "X-Amz-Credential=AKIAINLINE"
    end
  end

  describe "credentials resolve as AzureBlob's do" do
    test "a raw value wins for the call that carries it" do
      System.put_env("AWS_ACCESS_KEY_ID", "AKIAENVDEFAULT")
      System.put_env("AWS_SECRET_ACCESS_KEY", "env-secret")

      ctx =
        Context.new(
          bucket: "test-bucket",
          region: "us-east-1",
          access_key_id: "AKIAINLINE",
          secret_access_key: "inline"
        )

      assert {:ok, %{url: url}} = S3.direct_upload("k", ctx, %AshStorage.DirectUpload.Request{})
      assert url =~ "X-Amz-Credential=AKIAINLINE"
    end

    test "the env-var names carry an operation that starts from the row" do
      configure!(
        access_key_id_env: "S3_TEST_ACCESS_KEY_ID",
        secret_access_key_env: "S3_TEST_SECRET_ACCESS_KEY"
      )

      System.put_env("S3_TEST_ACCESS_KEY_ID", "AKIAFROMENV")
      System.put_env("S3_TEST_SECRET_ACCESS_KEY", "secret-from-env")

      row = prepare!()

      assert {:ok, %{url: url}} =
               S3.direct_upload(row.key, row_service!(row), %AshStorage.DirectUpload.Request{})

      assert url =~ "X-Amz-Credential=AKIAFROMENV"
    end

    test "without names, the AWS defaults apply" do
      System.put_env("AWS_ACCESS_KEY_ID", "AKIAENVDEFAULT")
      System.put_env("AWS_SECRET_ACCESS_KEY", "env-secret")

      ctx = Context.new(bucket: "test-bucket", region: "us-east-1")

      assert {:ok, %{url: url}} = S3.direct_upload("k", ctx, %AshStorage.DirectUpload.Request{})
      assert url =~ "X-Amz-Credential=AKIAENVDEFAULT"
    end

    test "nothing resolvable is an error, not a crash" do
      ctx = Context.new(bucket: "test-bucket", region: "us-east-1")

      missing = %AshStorage.Error.Invalid{reason: :missing_credentials, key: "k"}

      assert {:error, %{missing | operation: :stream}} == read(S3, "k", ctx)
      assert {:error, %{missing | operation: :head}} == S3.head("k", ctx)

      assert {:error, %{missing | operation: :direct_upload}} ==
               S3.direct_upload("k", ctx, %AshStorage.DirectUpload.Request{})

      assert {:error, %{missing | operation: :url}} ==
               S3.url(
                 "k",
                 Context.new(bucket: "test-bucket", presigned: true),
                 %AshStorage.Service.UrlOptions{}
               )
    end
  end

  describe "url/3" do
    test "`expires_in` of the URL options shortens the URL's life and never lengthens it" do
      expires = fn service_opts, options ->
        ctx =
          Context.new(
            [
              bucket: "test-bucket",
              region: "us-east-1",
              access_key_id: "AKIA",
              secret_access_key: "s",
              presigned: true
            ] ++ service_opts
          )

        {:ok, url} = S3.url("k", ctx, struct!(AshStorage.Service.UrlOptions, options))
        URI.decode_query(URI.parse(url).query)["X-Amz-Expires"]
      end

      assert expires.([], []) == "86400"
      assert expires.([], expires_in: 90) == "90"
      assert expires.([], expires_in: 100_000) == "86400"
      assert expires.([expires_in: 600], expires_in: 90) == "90"
      assert expires.([expires_in: 600], expires_in: 3600) == "600"
    end
  end

  describe "direct_upload/3" do
    @md5 Base.encode64(:erlang.md5("hello"))
    @sha256 Base.encode64(:crypto.hash(:sha256, "hello"))

    @md5_request %AshStorage.DirectUpload.Request{
      filename: "a.txt",
      content_type: "text/plain",
      byte_size: 5,
      checksum: {:md5, @md5},
      expires_in: 600,
      max_size: 10
    }

    defp signed_at(datetime) do
      <<y::binary-4, mo::binary-2, d::binary-2, "T", h::binary-2, mi::binary-2, s::binary-2, "Z">> =
        datetime

      {:ok, signed_at, 0} = DateTime.from_iso8601("#{y}-#{mo}-#{d}T#{h}:#{mi}:#{s}Z")
      signed_at
    end

    defp s3_ctx(opts) do
      Context.new(
        [
          bucket: "test-bucket",
          region: "us-east-1",
          access_key_id: "AKIA",
          secret_access_key: "s"
        ] ++
          opts
      )
    end

    test "a presigned PUT signs the declared headers and lives as long as the request says" do
      assert {:ok,
              %AshStorage.DirectUpload.Target{
                url: url,
                method: :put,
                headers: headers,
                fields: %{},
                expires_at: expires_at,
                checksum_algorithm: :md5
              }} = S3.direct_upload("k", s3_ctx([]), @md5_request)

      assert headers == %{
               "content-type" => "text/plain",
               "content-length" => "5",
               "content-md5" => @md5
             }

      params = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert params["X-Amz-SignedHeaders"] == "content-length;content-md5;content-type;host"
      assert params["X-Amz-Expires"] == "600"
      assert DateTime.diff(expires_at, signed_at(params["X-Amz-Date"])) == 600
    end

    test "a presigned PUT signs a declared SHA-256, and lives 900 seconds by default" do
      request = %{@md5_request | checksum: {:sha256, @sha256}, expires_in: nil}

      assert {:ok, %{url: url, headers: headers, checksum_algorithm: :sha256}} =
               S3.direct_upload("k", s3_ctx([]), request)

      assert headers["x-amz-checksum-sha256"] == @sha256
      refute Map.has_key?(headers, "content-md5")

      params = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert params["X-Amz-SignedHeaders"] ==
               "content-length;content-type;host;x-amz-checksum-sha256"

      assert params["X-Amz-Expires"] == "900"
    end

    test "a presigned POST form's policy holds the key, the type and the exact size" do
      ctx = s3_ctx(direct_upload_method: :post)

      assert {:ok,
              %AshStorage.DirectUpload.Target{
                url: "https://test-bucket.s3.amazonaws.com",
                method: :post,
                headers: %{},
                fields: fields,
                expires_at: expires_at,
                checksum_algorithm: :md5
              }} = S3.direct_upload("k", ctx, @md5_request)

      assert Map.keys(fields) |> Enum.sort() ==
               ~w(Content-Type key policy x-amz-algorithm x-amz-credential x-amz-date x-amz-signature)

      assert fields["key"] == "k"
      assert fields["Content-Type"] == "text/plain"
      assert fields["x-amz-algorithm"] == "AWS4-HMAC-SHA256"

      # the form is dated when it was signed, and expires with the target
      signed_at = signed_at(fields["x-amz-date"])
      assert DateTime.diff(DateTime.utc_now(), signed_at) in 0..2
      assert DateTime.diff(expires_at, signed_at) == 600

      date = binary_part(fields["x-amz-date"], 0, 8)
      assert fields["x-amz-credential"] == "AKIA/#{date}/us-east-1/s3/aws4_request"

      policy = fields["policy"] |> Base.decode64!() |> Jason.decode!()
      {:ok, policy_expiry, _} = DateTime.from_iso8601(policy["expiration"])
      assert DateTime.compare(expires_at, policy_expiry) == :eq

      assert policy["conditions"] == [
               %{"bucket" => "test-bucket"},
               ["eq", "$key", "k"],
               ["eq", "$Content-Type", "text/plain"],
               ["content-length-range", 5, 5],
               %{"x-amz-algorithm" => "AWS4-HMAC-SHA256"},
               %{"x-amz-credential" => fields["x-amz-credential"]},
               %{"x-amz-date" => fields["x-amz-date"]}
             ]

      # signed with SigV4, as the S3 library signs one
      assert fields["x-amz-signature"] ==
               Req.Utils.aws_sigv4(fields["policy"], date, "us-east-1", "s3", "s")
    end

    test "a target carries the service's :cache_control, signed" do
      value = "public, max-age=60"

      assert {:ok, %{url: url, headers: headers}} =
               S3.direct_upload("k", s3_ctx(cache_control: value), @md5_request)

      assert headers["cache-control"] == value
      params = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert params["X-Amz-SignedHeaders"] ==
               "cache-control;content-length;content-md5;content-type;host"

      ctx = s3_ctx(cache_control: value, direct_upload_method: :post)
      assert {:ok, %{fields: fields}} = S3.direct_upload("k", ctx, @md5_request)
      assert fields["Cache-Control"] == value
      policy = fields["policy"] |> Base.decode64!() |> Jason.decode!()
      assert ["eq", "$Cache-Control", value] in policy["conditions"]
    end

    test "a POST form goes to the endpoint, and limits the size when none is declared" do
      ctx = s3_ctx(direct_upload_method: :post, endpoint_url: "http://localhost:9000")
      request = %{@md5_request | byte_size: nil, content_type: nil}

      assert {:ok, %{url: "http://localhost:9000/test-bucket", fields: fields}} =
               S3.direct_upload("k", ctx, request)

      refute Map.has_key?(fields, "Content-Type")
      conditions = (fields["policy"] |> Base.decode64!() |> Jason.decode!())["conditions"]
      assert ["content-length-range", 0, 10] in conditions
      refute Enum.any?(conditions, &match?(["eq", "$Content-Type", _], &1))
    end

    test "a PUT target carries the key percent-encoded, a POST form's key field as it is" do
      for {key, path} <- [
            {"a b/#{"été"}.txt", "a%20b/%C3%A9t%C3%A9.txt"},
            {"p/q?x#y%41", "p/q%3Fx%23y%2541"}
          ] do
        assert {:ok, %AshStorage.DirectUpload.Target{url: url}} =
                 S3.direct_upload(key, s3_ctx([]), %AshStorage.DirectUpload.Request{})

        # the bucket is in the host name
        assert URI.parse(url).path == "/" <> path

        assert {:ok, %AshStorage.DirectUpload.Target{fields: fields}} =
                 S3.direct_upload(
                   key,
                   s3_ctx(direct_upload_method: :post),
                   %AshStorage.DirectUpload.Request{}
                 )

        assert fields["key"] == key
      end
    end

    test "verifies no checksum when none is declared, nor a SHA-256 by POST" do
      assert {:ok, %AshStorage.DirectUpload.Target{checksum_algorithm: nil}} =
               S3.direct_upload("k", s3_ctx([]), %AshStorage.DirectUpload.Request{})

      sha256_request = %{@md5_request | checksum: {:sha256, @sha256}}

      assert {:ok, %AshStorage.DirectUpload.Target{fields: fields, checksum_algorithm: nil}} =
               S3.direct_upload("k", s3_ctx(direct_upload_method: :post), sha256_request)

      refute fields["policy"] |> Base.decode64!() =~ @sha256
    end
  end

  describe "AWS_ENDPOINT_URL_S3" do
    alias AshStorage.DirectUpload.Request
    alias AshStorage.Service.UrlOptions
    alias AshStorage.Test.FixedHttpServer

    test "is the endpoint of every request and every URL of a service without :endpoint_url" do
      endpoint = FixedHttpServer.start(200, [], "")
      System.put_env("AWS_ENDPOINT_URL_S3", endpoint)

      assert {:ok, %{}} = S3.upload("k", source("data"), s3_ctx([]))
      assert {:ok, ""} = read(S3, "k", s3_ctx([]))
      assert {:ok, _} = S3.head("k", s3_ctx([]))
      assert :ok = S3.delete("k", s3_ctx([]))

      for method <- ~w(PUT GET HEAD DELETE) do
        request = "#{method} /test-bucket/k HTTP"
        assert_receive {:fixed_http_request, ^request <> _}
      end

      object = endpoint <> "/test-bucket/k"
      assert {:ok, ^object} = S3.url("k", s3_ctx([]), %UrlOptions{})

      assert {:ok, presigned} = S3.url("k", s3_ctx(presigned: true), %UrlOptions{})
      assert {:ok, %{method: :put, url: target}} = S3.direct_upload("k", s3_ctx([]), %Request{})
      for url <- [presigned, target], do: assert(String.starts_with?(url, object <> "?"))

      form = endpoint <> "/test-bucket"

      assert {:ok, %{method: :post, url: ^form}} =
               S3.direct_upload("k", s3_ctx(direct_upload_method: :post), %Request{})
    end

    test "gives way to :endpoint_url, and is not read when empty" do
      System.put_env("AWS_ENDPOINT_URL_S3", "http://from-env.test")

      assert S3.url("k", s3_ctx(endpoint_url: "http://option.test"), %UrlOptions{}) ==
               {:ok, "http://option.test/test-bucket/k"}

      System.put_env("AWS_ENDPOINT_URL_S3", "")

      assert S3.url("k", s3_ctx([]), %UrlOptions{}) ==
               {:ok, "https://s3.us-east-1.amazonaws.com/test-bucket/k"}
    end
  end

  describe "errors from S3" do
    alias AshStorage.Error
    alias AshStorage.Test.FixedHttpServer

    defp answering(status, body \\ "", headers \\ []) do
      Context.new(
        bucket: "b",
        region: "us-east-1",
        endpoint_url: FixedHttpServer.start(status, headers, body),
        access_key_id: "AKIATEST",
        secret_access_key: "test-secret"
      )
    end

    defp s3_error(code), do: "<?xml version=\"1.0\"?><Error><Code>#{code}</Code></Error>"

    test "404 is NotFound, and :ok for a delete" do
      ctx = answering(404, s3_error("NoSuchKey"))

      assert {:error, %Error.NotFound{operation: :stream, key: "k"}} = read(S3, "k", ctx)
      assert :ok = S3.delete("k", ctx)
    end

    test "an error names the service of the context" do
      ctx = %{answering(403, s3_error("AccessDenied")) | service: :archive}

      assert {:error, %Error.Denied{service: :archive}} = read(S3, "k", ctx)

      ctx = %{answering(404, s3_error("NoSuchKey")) | service: :archive}
      assert {:error, %Error.NotFound{service: :archive}} = read(S3, "k", ctx)
    end

    test "401 and 403 are Denied, with S3's code" do
      assert {:error, %Error.Denied{operation: :stream, reason: "AccessDenied"}} =
               read(S3, "k", answering(403, s3_error("AccessDenied")))

      assert {:error, %Error.Denied{operation: :delete, reason: 401}} =
               S3.delete("k", answering(401))
    end

    test "a refused checksum is a ChecksumMismatch with the source's SHA-256" do
      sha256 = Base.encode64(:crypto.hash(:sha256, "data"))

      for code <- ["BadDigest", "InvalidDigest", "XAmzContentSHA256Mismatch"] do
        ctx = answering(400, s3_error(code))

        assert {:error,
                %Error.ChecksumMismatch{
                  operation: :upload,
                  key: "k",
                  algorithm: :sha256,
                  expected: ^sha256
                }} = S3.upload("k", source("data"), ctx)
      end
    end

    test "another 4xx is Invalid" do
      assert {:error, %Error.Invalid{operation: :upload, reason: "InvalidArgument"}} =
               S3.upload("k", source("data"), answering(400, s3_error("InvalidArgument")))

      assert {:error, %Error.Invalid{operation: :delete, reason: 409}} =
               S3.delete("k", answering(409))
    end

    test "a 5xx is Unavailable" do
      # 501, which Req does not retry
      assert {:error, %Error.Unavailable{operation: :upload, reason: "NotImplemented"}} =
               S3.upload("k", source("data"), answering(501, s3_error("NotImplemented")))
    end

    test "head/2 reports the object's SHA-256 when S3 holds one for the whole object" do
      sha256 = Base.encode64(:crypto.hash(:sha256, "data"))
      md5_hex = Base.encode16(:crypto.hash(:md5, "data"), case: :lower)

      ctx =
        answering(200, "", [
          {"x-amz-checksum-sha256", sha256},
          {"etag", ~s("#{md5_hex}")},
          {"content-type", "text/plain"}
        ])

      assert {:ok, %{checksum: {:sha256, ^sha256}, content_type: "text/plain"}} =
               S3.head("k", ctx)
    end

    test "head/2 reports the MD5 of a single-PUT ETag when S3 holds no whole SHA-256" do
      md5 = :crypto.hash(:md5, "data")
      md5_b64 = Base.encode64(md5)
      etag = ~s("#{Base.encode16(md5, case: :lower)}")

      assert {:ok, %{checksum: {:md5, ^md5_b64}, content_type: nil}} =
               S3.head("k", answering(200, "", [{"etag", etag}]))

      # a multipart object's SHA-256 is of its parts' checksums
      ctx = answering(200, "", [{"x-amz-checksum-sha256", "AAAA-3"}, {"etag", etag}])
      assert {:ok, %{checksum: {:md5, ^md5_b64}}} = S3.head("k", ctx)
    end

    test "upload/3 sends the source's SHA-256, and head/2 asks for the object's" do
      sha256 = Base.encode64(:crypto.hash(:sha256, "data"))

      assert {:ok, %{}} = S3.upload("k", source("data"), answering(200))
      assert_receive {:fixed_http_request, "PUT " <> _ = put}
      assert put =~ ~r/\r\nx-amz-checksum-sha256: #{Regex.escape(sha256)}\r\n/i

      assert {:ok, _} = S3.head("k", answering(200))
      assert_receive {:fixed_http_request, "HEAD " <> _ = head}
      assert head =~ ~r/\r\nx-amz-checksum-mode: ENABLED(\r\n|$)/i
    end

    test "upload/3 sends the service's :cache_control, and none without it" do
      ctx = answering(200)

      with_option = %{
        ctx
        | service_opts: [cache_control: "public, max-age=60"] ++ ctx.service_opts
      }

      assert {:ok, %{}} = S3.upload("k", source("data"), with_option)
      assert_receive {:fixed_http_request, "PUT " <> _ = put}
      assert put =~ ~r/\r\ncache-control: public, max-age=60\r\n/i

      assert {:ok, %{}} = S3.upload("k", source("data"), ctx)
      assert_receive {:fixed_http_request, "PUT " <> _ = put}
      refute put =~ ~r/\r\ncache-control:/i
    end

    test "head/2 reports the object's size and type" do
      ctx = answering(200, "", [{"content-length", "20971520"}, {"content-type", "image/png"}])
      assert {:ok, %{byte_size: 20_971_520, content_type: "image/png"}} = S3.head("k", ctx)

      # an empty object, and one S3 names no type of
      ctx = answering(200, "", [{"content-length", "0"}])
      assert {:ok, %{byte_size: 0, content_type: nil}} = S3.head("k", ctx)
    end

    test "upload/3 sends the source's content type, and none for a source without one" do
      for {opts, sent} <- [
            {[content_type: "image/png"], ["image/png"]},
            {[content_type: ""], []},
            {[], []}
          ] do
        assert {:ok, %{}} = S3.upload("k", source("data", opts), answering(200))
        assert_receive {:fixed_http_request, "PUT " <> _ = put}

        assert ~r/\r\ncontent-type: ([^\r]*)/i
               |> Regex.scan(put, capture: :all_but_first)
               |> List.flatten() == sent
      end
    end

    # Keys that a URL would read otherwise, and the path each is sent as
    @odd_keys [
      {"a b/#{"été"}.txt", "a%20b/%C3%A9t%C3%A9.txt"},
      {"p/a%41b", "p/a%2541b"},
      {"p/q?x=1", "p/q%3Fx%3D1"},
      {"p/h#x", "p/h%23x"}
    ]

    test "upload, read, head and delete send the key percent-encoded" do
      for {key, path} <- @odd_keys do
        assert {:ok, %{}} = S3.upload(key, source("data"), answering(200))
        assert_receive {:fixed_http_request, "PUT /b/" <> rest}
        assert String.starts_with?(rest, path <> " HTTP")

        assert {:ok, "data"} = read(S3, key, answering(200, "data"))
        assert_receive {:fixed_http_request, "GET /b/" <> rest}
        assert String.starts_with?(rest, path <> " HTTP")

        assert {:ok, _} = S3.head(key, answering(200))
        assert_receive {:fixed_http_request, "HEAD /b/" <> rest}
        assert String.starts_with?(rest, path <> " HTTP")

        assert :ok = S3.delete(key, answering(204))
        assert_receive {:fixed_http_request, "DELETE /b/" <> rest}
        assert String.starts_with?(rest, path <> " HTTP")
      end
    end

    test "head/2 reports no checksum for a multipart ETag" do
      ctx = answering(200, "", [{"etag", ~s("#{String.duplicate("a", 32)}-2")}])
      assert {:ok, %{checksum: nil}} = S3.head("k", ctx)
      assert {:ok, %{checksum: nil}} = S3.head("k", answering(200))
    end

    test "a read sends no range, and a range is S3's Range header" do
      assert {:ok, stream} = S3.stream("k", answering(200, "0123456789"), [])
      assert "0123456789" == Enum.join(stream)
      assert_receive {:fixed_http_request, "GET " <> _ = whole}
      refute whole =~ ~r/\r\nrange:/i

      assert {:ok, stream} = S3.stream("k", answering(206, "2345"), range: {2, 5})
      assert "2345" == Enum.join(stream)
      assert_receive {:fixed_http_request, "GET " <> _ = part}
      assert part =~ ~r/\r\nrange: bytes=2-5(\r\n|$)/i

      assert {:ok, _stream} = S3.stream("k", answering(206, "789"), range: {7, nil})
      assert_receive {:fixed_http_request, "GET " <> _ = rest}
      assert rest =~ ~r/\r\nrange: bytes=7-(\r\n|$)/i
    end

    test "a range past the end is empty, and a range answered with the whole object is Unavailable" do
      assert {:ok, []} =
               S3.stream("k", answering(416, s3_error("InvalidRange")), range: {12, 14})

      assert {:error, %Error.Unavailable{operation: :stream, key: "k", reason: :range_ignored}} =
               S3.stream("k", answering(200, "0123456789"), range: {2, 5})
    end

    test "a full read pool fails reads within `:read_pool_timeout`, and not the other requests" do
      url =
        FixedHttpServer.start_script([
          {200, [{"content-length", "100000"}], ["abc", :stall]},
          {200, [], ""}
        ])

      # The wait is an option of the request, not of the pool: the read that
      # holds the pool waits long, the reads that must fail briefly, on one pool.
      ctx = fn wait ->
        Context.new(
          bucket: "b",
          region: "us-east-1",
          endpoint_url: url,
          access_key_id: "AKIATEST",
          secret_access_key: "test-secret",
          read_pool_size: 1,
          read_pool_timeout: wait
        )
      end

      assert {:ok, held} = S3.stream("k", ctx.(30_000), [])
      ctx = ctx.(50)

      assert {:ok, _} = S3.head("k", ctx)
      assert {:ok, %{}} = S3.upload("other", source("data"), ctx)
      assert :ok = S3.delete("other", ctx)

      full = %Error.Unavailable{operation: :stream, key: "k", reason: :pool_timeout}
      started = System.monotonic_time(:millisecond)
      assert {:error, ^full} = S3.stream("k", ctx, [])
      waited = System.monotonic_time(:millisecond) - started
      # 50 ms asked, where the default is 5 seconds
      assert waited < 2_000
      # a whole read goes through the read pool too
      assert {:error, ^full} = read(S3, "k", ctx)

      assert {:halted, nil} = Enumerable.reduce(held, {:halt, nil}, fn _, acc -> {:halt, acc} end)
    end

    @tag capture_log: true
    test "a read offers the configured TLS versions, as the other requests do" do
      # A server that accepts TLS 1.3 only: it refuses a client that offers
      # TLS 1.2 alone with the alert `protocol_version`, and goes on past the
      # version with a client that offers TLS 1.3. No handshake completes;
      # the certificate is made here.
      key = {:namedCurve, :secp256r1}
      chain = %{root: [key: key], intermediates: [], peer: [key: key]}

      %{server_config: server_config} =
        :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

      {:ok, listen} =
        :ssl.listen(
          0,
          [ip: {127, 0, 0, 1}, versions: [:"tlsv1.3"], active: false] ++ server_config
        )

      on_exit(fn -> :ssl.close(listen) end)
      {:ok, {_, port}} = :ssl.sockname(listen)
      test = self()
      spawn_link(fn -> accept_tls(listen, test) end)

      ctx = fn opts ->
        Context.new(
          [
            bucket: "b",
            region: "us-east-1",
            endpoint_url: "https://localhost:#{port}",
            access_key_id: "AKIATEST",
            secret_access_key: "test-secret"
          ] ++ opts
        )
      end

      assert {:error, _} = S3.stream("k", ctx.([]), [])
      assert_receive {:tls_handshake, {:error, {:tls_alert, {:protocol_version, _}}}}, 5_000

      assert {:error, _} = S3.head("k", ctx.([]))
      assert_receive {:tls_handshake, {:error, {:tls_alert, {:protocol_version, _}}}}, 5_000

      assert {:error, _} = S3.stream("k", ctx.(tls_versions: "tlsv1.3"), [])
      assert_receive {:tls_handshake, result}, 5_000
      refute match?({:error, {:tls_alert, {:protocol_version, _}}}, result)
    end

    defp accept_tls(listen, test) do
      case :ssl.transport_accept(listen) do
        {:ok, socket} ->
          send(test, {:tls_handshake, :ssl.handshake(socket, 5_000)})
          accept_tls(listen, test)

        {:error, _} ->
          :ok
      end
    end

    test "a read pool option that is not a positive integer is Invalid, and nothing is sent" do
      for {option, reason} <- [
            read_pool_size: :invalid_read_pool_size,
            read_pool_timeout: :invalid_read_pool_timeout
          ],
          value <- [0, "5"] do
        ctx = answering(200, "data")
        ctx = %{ctx | service_opts: Keyword.put(ctx.service_opts, option, value)}

        assert {:error, %Error.Invalid{operation: :stream, key: "k", reason: ^reason}} =
                 S3.stream("k", ctx, [])

        refute_received {:fixed_http_request, _}
      end
    end

    test "no error holds the response body or a credential" do
      body = s3_error("AccessDenied") <> "<Message>secret detail</Message>"
      {:error, error} = read(S3, "k", answering(403, body))

      refute inspect(error) =~ "secret detail"
      refute inspect(error) =~ "test-secret"
      refute Exception.message(error) =~ "secret"
    end
  end

  describe "options that are refused" do
    test "`:cache_control` that is not a header value, by validate!/1" do
      module = Module.concat(__MODULE__, "BootCacheControl")
      compile_services(module, "service :configured")
      validate = &validate_services(module, configured: {S3, [cache_control: &1]})

      for value <- ["", "public\r\nx: y", :public, nil] do
        assert validate.(value) =~
                 ":configured is defined with `:cache_control` that is not a header value"
      end

      assert validate.("public, max-age=31536000, immutable") == :ok
    end

    for {option, value, message} <- [
          {:decode_body, true,
           ":m is defined with `:decode_body`, which AshStorage.Service.S3 no longer reads"},
          {:content_type, "text/plain",
           ":m is defined with `:content_type`, which AshStorage.Service.S3 no longer reads"},
          {:max_size, 10,
           ":m is defined with `:max_size`, which AshStorage.Service.S3 no longer reads"},
          {:read_pool_size, 0,
           ":m is defined with `:read_pool_size` that is not a positive integer"},
          {:read_pool_timeout, "5",
           ":m is defined with `:read_pool_timeout` that is not a positive integer"}
        ] do
      test "`#{inspect(option)}` #{inspect(value)}, in the services section" do
        module = Module.concat(__MODULE__, "Section#{unquote(Macro.camelize("#{option}"))}")
        opts = [{unquote(option), unquote(value)}, bucket: "b"]

        {message, output} =
          compile_services(module, "service :m, {AshStorage.Service.S3, #{inspect(opts)}}")

        assert message =~ unquote(message)
        assert output =~ unquote(message)
      end
    end

    for option <- [:read_pool_size, :read_pool_timeout] do
      test "`#{inspect(option)}` that is not a positive integer, by validate!/1" do
        module = Module.concat(__MODULE__, "Boot#{unquote(Macro.camelize("#{option}"))}")
        compile_services(module, "service :configured")
        validate = &validate_services(module, configured: {S3, [{unquote(option), &1}]})

        message = validate.("pool-option-value")

        assert message =~
                 ":configured is defined with `#{inspect(unquote(option))}` that is not a " <>
                   "positive integer"

        refute message =~ "pool-option-value"
        assert validate.(3) == :ok
      end
    end

    for {option, value} <- [
          decode_body: false,
          content_type: "text/plain",
          max_size: 10
        ] do
      test "`#{inspect(option)}`, which the service no longer reads, by validate!/1" do
        module = Module.concat(__MODULE__, "Boot#{unquote(Macro.camelize("#{option}"))}")
        compile_services(module, "service :configured")
        opts = [{:bucket, "b"}, {unquote(option), unquote(value)}]

        assert validate_services(module, configured: {S3, opts}) =~
                 ":configured is defined with `#{inspect(unquote(option))}`, " <>
                   "which AshStorage.Service.S3 no longer reads"
      end
    end
  end
end
