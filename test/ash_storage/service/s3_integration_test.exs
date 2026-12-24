defmodule AshStorage.Service.S3IntegrationTest do
  @moduledoc """
  Integration tests for AshStorage.Service.S3 against a real S3-compatible
  server, RustFS.

  These tests start a RustFS container via Docker, run the tests, and clean up.
  Requires Docker to be available. Tagged with :s3_integration so they can be
  excluded from normal test runs.
  """
  use ExUnit.Case, async: false

  import AshStorage.Test.Helpers,
    only: [source: 1, source: 2, mismatched_source: 1, read: 3, url!: 3, url!: 4]

  alias AshStorage.Service.Context
  alias AshStorage.Service.S3

  @moduletag :s3_integration

  if is_nil(System.find_executable("docker")) do
    @moduletag skip: "Docker is required to run S3 integration tests"
  end

  @bucket "ash-storage-test"
  @port 19_000
  @container_name "ash_storage_rustfs_test"

  @service_opts [
    bucket: @bucket,
    region: "us-east-1",
    access_key_id: "rustfsadmin",
    secret_access_key: "rustfsadmin",
    endpoint_url: "http://localhost:#{@port}"
  ]

  use AshStorage.Service.Conformance,
    service: {S3, Keyword.put(@service_opts, :presigned, true)},
    fetch: &__MODULE__.fetch/1,
    send: &__MODULE__.send_target/2,
    binds: [:byte_size, :content_type, :checksum],
    tags: [:s3_integration]

  setup_all do
    # Stop any leftover container from a previous run
    System.cmd("docker", ["rm", "-f", @container_name], stderr_to_stdout: true)

    # Start RustFS
    {_, 0} =
      System.cmd(
        "docker",
        [
          "run",
          "-d",
          "--name",
          @container_name,
          "-p",
          "#{@port}:9000",
          "-e",
          "RUSTFS_ACCESS_KEY=rustfsadmin",
          "-e",
          "RUSTFS_SECRET_KEY=rustfsadmin",
          "rustfs/rustfs:1.0.7"
        ],
        stderr_to_stdout: true
      )

    # Wait for RustFS to be ready
    :ok = wait_for_rustfs(30)

    # Create the test bucket
    :ok = create_bucket()

    on_exit(fn ->
      System.cmd("docker", ["rm", "-f", @container_name], stderr_to_stdout: true)
    end)

    :ok
  end

  defp ctx(extra_opts \\ []) do
    Context.new(Keyword.merge(@service_opts, extra_opts))
  end

  # The conformance suite's `fetch`: a URL's status, headers and raw body
  def fetch(url) do
    with {:ok, response} <- Req.get(url, decode_body: false, retry: false) do
      headers = for {name, values} <- response.headers, value <- values, do: {name, value}
      {:ok, %{status: response.status, headers: headers, body: response.body}}
    end
  end

  # The conformance suite's `send`: a `PUT` with the target's headers and
  # the length of the body, as a browser sends it, or a form of the
  # target's fields with the file last
  def send_target(%{method: :put} = target, body) do
    headers = Map.delete(target.headers, "content-length")

    with {:ok, response} <- Req.put(target.url, body: body, headers: headers, retry: false),
         do: {:ok, response.status}
  end

  def send_target(%{method: :post} = target, body) do
    with {:ok, response} <-
           Req.post(target.url,
             form_multipart: Enum.to_list(target.fields) ++ [{"file", {body, filename: "f.txt"}}],
             retry: false
           ),
         do: {:ok, response.status}
  end

  test "conformance: by POST, the target takes the declared bytes and refuses another size and type" do
    assert :ok =
             AshStorage.Service.Conformance.run(:direct_upload,
               service: {S3, Keyword.put(@service_opts, :direct_upload_method, :post)},
               send: &send_target/2,
               binds: [:byte_size, :content_type]
             )
  end

  describe "keys that a URL would read otherwise" do
    test "a space, text outside ASCII, %XX, ? and # reach the object they name, not an alias" do
      # each with the name a server gives a key sent as it is, which must
      # not be the object stored
      for {suffix, alias} <- [
            {"a b", nil},
            {"#{"été"}", nil},
            {"a%41b", "aAb"},
            {"a%2Fb", "a/b"},
            {"q?x=1", "q"},
            {"h#x", "h"}
          ] do
        prefix = unique_key()
        key = prefix <> "/" <> suffix
        other = unique_key()
        data = "bytes of #{suffix}"

        assert {:ok, %{}} = S3.upload(key, source(data), ctx())
        assert {:ok, ^data} = read(S3, key, ctx())
        assert {:ok, %{byte_size: size}} = S3.head(key, ctx())
        assert size == byte_size(data)

        if alias do
          assert {:error, %AshStorage.Error.NotFound{}} = S3.head(prefix <> "/" <> alias, ctx())
        end

        url = url!(S3, key, ctx(presigned: true))
        assert {:ok, %{status: 200, body: ^data}} = Req.get(url, decode_body: false, retry: false)

        assert {:ok, %AshStorage.DirectUpload.Target{url: put_url}} =
                 S3.direct_upload(
                   other <> "/" <> suffix,
                   ctx(),
                   %AshStorage.DirectUpload.Request{}
                 )

        assert {:ok, %{status: 200}} = Req.put(put_url, body: "direct", retry: false)
        assert {:ok, "direct"} = read(S3, other <> "/" <> suffix, ctx())

        assert :ok = S3.delete(key, ctx())
        assert {:error, %AshStorage.Error.NotFound{}} = S3.head(key, ctx())
      end
    end
  end

  describe "upload/3 and download/2" do
    test "round-trips binary data" do
      key = unique_key()
      assert {:ok, %{}} = S3.upload(key, source("hello s3"), ctx())
      assert {:ok, "hello s3"} = read(S3, key, ctx())
    end

    test "round-trips iolist data" do
      key = unique_key()
      assert {:ok, %{}} = S3.upload(key, source(["hello", " ", "s3"]), ctx())
      assert {:ok, "hello s3"} = read(S3, key, ctx())
    end

    test "round-trips binary data (large)" do
      key = unique_key()
      data = :crypto.strong_rand_bytes(1024 * 100)
      assert {:ok, %{}} = S3.upload(key, source(data), ctx())
      assert {:ok, ^data} = read(S3, key, ctx())
    end

    test "stream/3 hands over a large object in more than one chunk" do
      key = unique_key()
      data = :crypto.strong_rand_bytes(20 * 1024 * 1024)
      assert {:ok, %{}} = S3.upload(key, source(data), ctx())

      assert {:ok, stream} = S3.stream(key, ctx(), [])
      chunks = Enum.to_list(stream)

      assert length(chunks) > 1
      assert IO.iodata_to_binary(chunks) == data
    end

    test "reads that fill the read pool fail the next read, and not the other requests" do
      key = unique_key()
      data = :crypto.strong_rand_bytes(20 * 1024 * 1024)
      assert {:ok, %{}} = S3.upload(key, source(data), ctx())

      # The wait is an option of the request, not of the pool: both contexts
      # read on one pool, and only the read that must fail waits briefly.
      ctx = ctx(read_pool_size: 2, read_pool_timeout: 30_000)
      assert {:ok, first} = S3.stream(key, ctx, [])
      assert {:ok, second} = S3.stream(key, ctx, [])

      assert {:error, %AshStorage.Error.Unavailable{reason: :pool_timeout}} =
               S3.stream(key, ctx(read_pool_size: 2, read_pool_timeout: 50), [])

      other = unique_key()
      assert {:ok, %{byte_size: 20_971_520}} = S3.head(key, ctx)
      assert {:ok, %{}} = S3.upload(other, source("other"), ctx)
      assert :ok = S3.delete(other, ctx)

      for stream <- [first, second],
          do:
            assert(
              {:halted, nil} =
                Enumerable.reduce(stream, {:halt, nil}, fn _, acc -> {:halt, acc} end)
            )

      assert {:ok, ^data} = read(S3, key, ctx)
    end

    test "stream/3 reads a range of an object" do
      key = unique_key()
      assert {:ok, %{}} = S3.upload(key, source("0123456789"), ctx())

      assert {:ok, stream} = S3.stream(key, ctx(), range: {2, 5})
      assert "2345" == Enum.join(stream)
      assert {:ok, []} = S3.stream(key, ctx(), range: {10, nil})
    end

    test "download returns not_found for missing key" do
      assert {:error, %AshStorage.Error.NotFound{operation: :stream}} =
               read(S3, unique_key(), ctx())
    end

    test "round-trips bytes uploaded with a CSV content-type without auto-decoding" do
      key = unique_key()
      csv = "Name,Score\nAlice,95\nBob,87\n"

      :ok = raw_put_with_content_type(key, csv, "text/csv")
      assert {:ok, ^csv} = read(S3, key, ctx())
    end

    test "a read gets the stored bytes of JSON, even with the removed decode_body: true" do
      key = unique_key()
      json = ~s({"name":"Alice","score":95})

      :ok = raw_put_with_content_type(key, json, "application/json")

      assert {:ok, stream} = S3.stream(key, ctx(decode_body: true), [])
      assert json == Enum.join(stream)
    end

    test "accepts an upload whose source's SHA-256 matches the body, and head/2 reports it" do
      key = unique_key()
      data = "checksum-verified payload"
      sha256 = Base.encode64(:crypto.hash(:sha256, data))

      assert {:ok, %{}} = S3.upload(key, source(data), ctx())
      assert {:ok, ^data} = read(S3, key, ctx())

      size = byte_size(data)

      assert {:ok, %{byte_size: ^size, checksum: {:sha256, ^sha256}}} = S3.head(key, ctx())
    end

    test "rejects an upload whose source's SHA-256 doesn't match the body, and stores nothing" do
      key = unique_key()

      assert {:error, %AshStorage.Error.ChecksumMismatch{operation: :upload, algorithm: :sha256}} =
               S3.upload(key, mismatched_source("actual"), ctx())

      assert {:error, %AshStorage.Error.NotFound{}} = S3.head(key, ctx())
    end

    test "head/2 reports the MD5 of an object stored without a SHA-256" do
      key = unique_key()
      csv = "Name,Score\n"

      :ok = raw_put_with_content_type(key, csv, "text/csv")
      md5 = Base.encode64(:crypto.hash(:md5, csv))

      assert {:ok, %{checksum: {:md5, ^md5}, content_type: "text/csv"}} = S3.head(key, ctx())
    end

    test "records the source's content type on the stored object" do
      # Regression: prior to forwarding Content-Type on PUT, S3-compatible
      # stores recorded `binary/octet-stream` on every object regardless
      # of what the caller passed.
      key = unique_key()

      source = source("fake jpeg bytes", content_type: "image/jpeg", filename: "x.jpg")
      assert {:ok, %{}} = S3.upload(key, source, ctx())

      assert head_content_type(key) == "image/jpeg"
      assert {:ok, %{content_type: "image/jpeg"}} = S3.head(key, ctx())
    end

    test "omits Content-Type header when the source has no content type" do
      # Strictly additive: a Context with no content_type should produce
      # the same wire request as before the change. The stored object
      # falls back to the service default (`application/octet-stream` on
      # RustFS; `binary/octet-stream` on real AWS S3) — neither is a
      # caller-supplied value.
      key = unique_key()
      assert {:ok, %{}} = S3.upload(key, source("no content type"), ctx())

      assert head_content_type(key) in ["application/octet-stream", "binary/octet-stream"]
    end
  end

  describe "delete/2" do
    test "deletes an existing object" do
      key = unique_key()
      S3.upload(key, source("data"), ctx())
      assert {:ok, _} = S3.head(key, ctx())

      assert :ok = S3.delete(key, ctx())
      assert {:error, %AshStorage.Error.NotFound{}} = S3.head(key, ctx())
    end

    test "succeeds for missing key" do
      assert :ok = S3.delete(unique_key(), ctx())
    end
  end

  describe "url/3" do
    test "generates a public URL" do
      key = unique_key()
      url = url!(S3, key, ctx())
      assert url == "http://localhost:#{@port}/#{@bucket}/#{key}"
    end

    test "generates a presigned URL that works" do
      key = unique_key()
      S3.upload(key, source("presigned content"), ctx())

      url = url!(S3, key, ctx(presigned: true))
      assert url =~ "X-Amz-Signature"

      # Actually fetch via the presigned URL
      assert {:ok, %{status: 200, body: "presigned content"}} = Req.get(url)
    end

    test "presigned URL respects expires_in" do
      key = unique_key()
      S3.upload(key, source("expiry test"), ctx())

      url = url!(S3, key, ctx(presigned: true, expires_in: 60))
      assert url =~ "X-Amz-Signature"
      assert url =~ "X-Amz-Expires=60"

      assert {:ok, %{status: 200, body: "expiry test"}} = Req.get(url)
    end

    test "a presigned URL with a disposition is answered with it and the content type" do
      key = unique_key()
      S3.upload(key, source("<b>not here</b>", content_type: "text/html"), ctx())

      url =
        url!(S3, key, ctx(presigned: true),
          disposition: :attachment,
          filename: "page.html",
          content_type: "text/plain"
        )

      assert {:ok, %{status: 200, headers: headers}} = Req.get(url, decode_body: false)
      assert headers["content-disposition"] == [~s(attachment; filename="page.html")]
      assert ["text/plain" <> _] = headers["content-type"]
    end
  end

  describe "`Plug.Blobs` redirecting to S3" do
    test "a redirected URL gives the file, and a part of it" do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [
          configurable: {AshStorage.Service.S3, Keyword.put(@service_opts, :presigned, true)}
        ]
      )

      post =
        AshStorage.Test.ConfigurablePost
        |> Ash.Changeset.for_create(:create, %{title: "redirected"})
        |> Ash.create!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :avatar, "redirected s3 content",
          filename: "redirected.txt",
          content_type: "text/plain"
        )

      token =
        AshStorage.Token.sign(
          %{"b" => to_string(blob.id), "m" => inspect(AshStorage.Test.Blob)},
          AshStorage.Test.Helpers.signing_secret(),
          purpose: :serve_blob
        )

      plug_opts =
        AshStorage.Plug.Blobs.init(blob_resource: AshStorage.Test.Blob, redirect: [:configurable])

      conn = AshStorage.Plug.Blobs.call(Plug.Test.conn(:get, "/" <> token), plug_opts)
      assert conn.status == 302
      [location] = Plug.Conn.get_resp_header(conn, "location")

      assert {:ok, %{status: 200, body: "redirected s3 content", headers: headers}} =
               Req.get(location, decode_body: false, retry: false)

      assert headers["content-disposition"] == [~s(attachment; filename="redirected.txt")]

      assert {:ok, %{status: 206, body: "dire"}} =
               Req.get(location,
                 headers: [{"range", "bytes=2-5"}],
                 decode_body: false,
                 retry: false
               )
    after
      Application.delete_env(:ash_storage, AshStorage.Test.Blob)
    end
  end

  describe "prefix option" do
    test "prefixes keys in storage" do
      key = unique_key()
      prefixed_ctx = ctx(prefix: "uploads/")

      assert {:ok, %{}} = S3.upload(key, source("prefixed data"), prefixed_ctx)
      assert {:ok, "prefixed data"} = read(S3, key, prefixed_ctx)

      # The actual S3 key should be prefixed
      assert {:ok, "prefixed data"} =
               read(S3, "uploads/#{key}", ctx())
    end
  end

  describe "`Plug.Blobs` with S3" do
    setup do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: {AshStorage.Service.S3, @service_opts}]
      )

      on_exit(fn -> Application.delete_env(:ash_storage, AshStorage.Test.Blob) end)

      post =
        AshStorage.Test.ConfigurablePost
        |> Ash.Changeset.for_create(:create, %{title: "served"})
        |> Ash.create!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :avatar, "served s3 content",
          filename: "served.txt",
          content_type: "text/plain"
        )

      token =
        AshStorage.Token.sign(
          %{"b" => to_string(blob.id), "m" => inspect(AshStorage.Test.Blob)},
          AshStorage.Test.Helpers.signing_secret(),
          purpose: :serve_blob
        )

      %{blob: blob, path: "/" <> token}
    end

    test "serves a blob's file", %{path: path} do
      conn =
        Plug.Test.conn(:get, path)
        |> AshStorage.Plug.Blobs.call(
          AshStorage.Plug.Blobs.init(blob_resource: AshStorage.Test.Blob)
        )

      assert conn.status == 200
      assert conn.resp_body == "served s3 content"
    end

    test "returns 404 for a blob whose file is missing", %{blob: blob, path: path} do
      :ok = S3.delete(blob.key, ctx())

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          conn =
            Plug.Test.conn(:get, path)
            |> AshStorage.Plug.Blobs.call(
              AshStorage.Plug.Blobs.init(blob_resource: AshStorage.Test.Blob)
            )

          assert conn.status == 404
        end)

      assert log =~ "its service has no file for it"
    end
  end

  describe "a direct upload's target" do
    @hello_md5 Base.encode64(:erlang.md5("hello"))
    @hello_sha256 Base.encode64(:crypto.hash(:sha256, "hello"))

    defp target(opts, request_opts \\ []) do
      key = unique_key()

      request =
        struct!(
          %AshStorage.DirectUpload.Request{
            filename: "f.txt",
            content_type: "text/plain",
            byte_size: 5,
            expires_in: 900,
            max_size: 100
          },
          request_opts
        )

      {:ok, target} = S3.direct_upload(key, ctx(opts), request)
      {key, target}
    end

    # As a browser sends it: the target's headers, but the length of the body
    defp put(target, body, headers \\ %{}) do
      headers =
        target.headers
        |> Map.delete("content-length")
        |> Map.merge(headers)
        |> Enum.reject(fn {_name, value} -> is_nil(value) end)

      {:ok, %{status: status}} = Req.put(target.url, body: body, headers: headers, retry: false)
      status
    end

    defp post(target, body, fields \\ %{}) do
      fields = target.fields |> Map.merge(fields) |> Enum.reject(&is_nil(elem(&1, 1)))

      {:ok, %{status: status}} =
        Req.post(target.url,
          form_multipart: fields ++ [{"file", {body, filename: "f.txt"}}],
          retry: false
        )

      status
    end

    test "by PUT takes the declared bytes, with the declared type" do
      {key, target} = target([])
      assert put(target, "hello") in 200..299
      assert {:ok, %{byte_size: 5, content_type: "text/plain"}} = S3.head(key, ctx())
    end

    test "by PUT refuses another size and another type, and stores nothing" do
      {key, target} = target([])

      assert put(target, "hello!") == 403
      assert put(target, "hell") == 403
      assert put(target, "hello", %{"content-type" => "text/html"}) == 403
      assert put(target, "hello", %{"content-type" => nil}) == 403

      assert {:error, %AshStorage.Error.NotFound{}} = S3.head(key, ctx())
    end

    test "by PUT refuses other bytes of the declared size with a declared checksum" do
      for checksum <- [{:md5, @hello_md5}, {:sha256, @hello_sha256}] do
        {key, target} = target([], checksum: checksum)

        assert put(target, "jello") in 400..403
        assert {:error, %AshStorage.Error.NotFound{}} = S3.head(key, ctx())

        assert put(target, "hello") in 200..299
        assert {:ok, %{checksum: reported}} = S3.head(key, ctx())
        assert reported == checksum
      end
    end

    test "by PUT takes a file of no bytes" do
      {key, target} = target([], byte_size: 0)
      assert put(target, "") in 200..299
      assert {:ok, %{byte_size: 0}} = S3.head(key, ctx())
    end

    test "by POST takes the declared bytes, with the declared type" do
      {key, target} = target(direct_upload_method: :post)
      assert post(target, "hello") in 200..299
      assert {:ok, %{byte_size: 5, content_type: "text/plain"}} = S3.head(key, ctx())
    end

    test "by POST refuses another size and another type, and stores nothing" do
      {key, target} = target(direct_upload_method: :post)

      assert post(target, "hello!") in 400..403
      assert post(target, "hell") in 400..403
      assert post(target, "hello", %{"Content-Type" => "text/html"}) in 400..403

      assert {:error, %AshStorage.Error.NotFound{}} = S3.head(key, ctx())
    end

    test "stores the service's :cache_control, as upload/3 does, and S3 sends it" do
      value = "public, max-age=31536000, immutable"

      uploaded = unique_key()
      assert {:ok, %{}} = S3.upload(uploaded, source("hello"), ctx(cache_control: value))

      {put_key, put_target} = target(cache_control: value)
      assert put(put_target, "hello") in 200..299

      {post_key, post_target} = target(cache_control: value, direct_upload_method: :post)
      assert post(post_target, "hello") in 200..299

      for key <- [uploaded, put_key, post_key] do
        assert {:ok, %{status: 200, headers: headers, body: "hello"}} =
                 fetch(url!(S3, key, ctx(presigned: true)))

        assert {"cache-control", value} in headers
      end
    end

    test "refuses another Cache-Control than the service's, or none, and stores nothing" do
      value = "public, max-age=60"

      for other <- ["no-store", nil] do
        {key, target} = target(cache_control: value)
        assert put(target, "hello", %{"cache-control" => other}) == 403
        assert {:error, %AshStorage.Error.NotFound{}} = S3.head(key, ctx())

        {key, target} = target(cache_control: value, direct_upload_method: :post)
        assert post(target, "hello", %{"Cache-Control" => other}) in 400..403
        assert {:error, %AshStorage.Error.NotFound{}} = S3.head(key, ctx())
      end
    end

    test "by POST refuses a form after it expires" do
      {key, target} = target([direct_upload_method: :post], expires_in: 1)
      Process.sleep(2_100)

      assert post(target, "hello") in 400..403
      assert {:error, %AshStorage.Error.NotFound{}} = S3.head(key, ctx())
    end
  end

  describe "end-to-end with Operations" do
    setup do
      AshStorage.Service.Test.reset!()
      :ok
    end

    test "attach and load via S3" do
      # ConfigurablePost names `:configurable`, which config redefines here
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: {AshStorage.Service.S3, @service_opts}]
      )

      post =
        AshStorage.Test.ConfigurablePost
        |> Ash.Changeset.for_create(:create, %{title: "s3 post"})
        |> Ash.create!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :avatar, "s3 file content",
          filename: "s3test.txt",
          content_type: "text/plain"
        )

      assert blob.filename == "s3test.txt"
      assert blob.service_name == "configurable"

      # Verify file is actually in S3
      assert {:ok, "s3 file content"} = read(S3, blob.key, ctx())

      # Load the attachment via Ash
      post = Ash.load!(post, avatar: :blob)
      assert post.avatar.blob.key == blob.key

      # URL calculation should return S3 URL
      post = Ash.load!(post, :avatar_url)
      assert post.avatar_url == "http://localhost:#{@port}/#{@bucket}/#{blob.key}"

      # Presigned URL calculation via config override
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [
          configurable: {AshStorage.Service.S3, Keyword.put(@service_opts, :presigned, true)}
        ]
      )

      # Re-read the post to clear cached calculations
      post = Ash.get!(AshStorage.Test.ConfigurablePost, post.id)
      post = Ash.load!(post, :avatar_url)
      assert post.avatar_url =~ "X-Amz-Signature"

      # Reset to plain URLs for purge
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: {AshStorage.Service.S3, @service_opts}]
      )

      # Purge should remove from S3
      {:ok, _} = AshStorage.Operations.purge(post, :avatar)
      assert {:error, %AshStorage.Error.NotFound{}} = S3.head(blob.key, ctx())
    after
      Application.delete_env(:ash_storage, AshStorage.Test.Blob)
    end

    test "direct upload flow via S3" do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: {AshStorage.Service.S3, @service_opts}]
      )

      # Step 1: Prepare direct upload — creates blob, gets presigned URL
      {:ok,
       %AshStorage.DirectUpload{signed_blob_id: signed_id, url: upload_url, method: :put} = upload} =
        AshStorage.Operations.prepare_direct_upload(
          AshStorage.Test.ConfigurablePost,
          :avatar,
          filename: "direct.txt",
          content_type: "text/plain",
          byte_size: 14
        )

      blob = AshStorage.Test.Helpers.prepared_blob!(upload, AshStorage.Test.Blob)

      assert blob.filename == "direct.txt"
      assert blob.service_name == "configurable"
      assert upload_url != nil

      # Step 2: Client uploads directly to S3 using presigned PUT URL, with
      # the target's headers
      assert {:ok, %{status: status}} =
               Req.put(upload_url, body: "direct content", headers: upload.headers, retry: false)

      assert status in [200, 204]

      # Step 3: Create record and attach the blob
      post =
        AshStorage.Test.ConfigurablePost
        |> Ash.Changeset.for_create(:create, %{title: "direct upload post"})
        |> Ash.create!()

      post =
        post
        |> Ash.Changeset.for_update(:attach_avatar_blob, %{avatar_blob_id: signed_id})
        |> Ash.update!()

      # Verify file is actually in S3
      assert {:ok, "direct content"} = read(S3, blob.key, ctx())

      # Verify loadable via Ash
      post = Ash.load!(post, avatar: :blob)
      assert post.avatar.blob.filename == "direct.txt"
    after
      Application.delete_env(:ash_storage, AshStorage.Test.Blob)
    end
  end

  # -- Helpers --

  defp raw_put_with_content_type(key, body, content_type) do
    url = "#{@service_opts[:endpoint_url]}/#{@bucket}/#{key}"

    {:ok, %{status: status}} =
      Req.put(url,
        body: body,
        headers: %{"content-type" => content_type},
        aws_sigv4: [
          service: :s3,
          region: @service_opts[:region],
          access_key_id: @service_opts[:access_key_id],
          secret_access_key: @service_opts[:secret_access_key]
        ]
      )

    if status in 200..299, do: :ok, else: {:error, status}
  end

  defp unique_key do
    "test/#{System.unique_integer([:positive])}-#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"
  end

  # RustFS answers the readiness path MinIO defines. It answers 503 while it
  # starts, so the probe does not use Req's retries, which would log each one.
  defp wait_for_rustfs(0), do: {:error, :timeout}

  defp wait_for_rustfs(attempts) do
    case Req.get("http://localhost:#{@port}/minio/health/ready", retry: false) do
      {:ok, %{status: 200}} ->
        :ok

      _ ->
        Process.sleep(1000)
        wait_for_rustfs(attempts - 1)
    end
  end

  defp create_bucket do
    sigv4_opts = [
      service: :s3,
      region: "us-east-1",
      access_key_id: @service_opts[:access_key_id],
      secret_access_key: @service_opts[:secret_access_key]
    ]

    case Req.put("http://localhost:#{@port}/#{@bucket}",
           aws_sigv4: sigv4_opts,
           body: ""
         ) do
      {:ok, %{status: status}} when status in [200, 409] -> :ok
      other -> {:error, other}
    end
  end

  # Issue a SigV4-signed HEAD straight at the server and return the
  # `content-type` response header. `S3.head/2` only surfaces
  # size + checksums, so we go to the wire when we need the actual MIME.
  defp head_content_type(key) do
    {:ok, %{status: 200, headers: headers}} =
      Req.head("http://localhost:#{@port}/#{@bucket}/#{key}",
        aws_sigv4: [
          service: :s3,
          region: "us-east-1",
          access_key_id: @service_opts[:access_key_id],
          secret_access_key: @service_opts[:secret_access_key]
        ]
      )

    headers |> Map.get("content-type", []) |> List.first()
  end
end
