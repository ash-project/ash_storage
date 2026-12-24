defmodule AshStorage.Service.AzureBlobIntegrationTest do
  @moduledoc """
  Integration tests for AshStorage.Service.AzureBlob against a real Azurite instance.

  These tests start an Azurite container via Docker, run the tests, and clean up.
  Requires Docker to be available. Tagged with :azure_integration so they can be
  excluded from normal test runs.
  """
  use ExUnit.Case, async: false

  import AshStorage.Test.Helpers,
    only: [source: 1, source: 2, mismatched_source: 1, read: 3, url!: 3, url!: 4]

  alias AshStorage.Service.AzureBlob
  alias AshStorage.Service.Context
  alias AshStorage.Service.UrlOptions

  @moduletag :azure_integration

  if is_nil(System.find_executable("docker")) do
    @moduletag skip: "Docker is required to run Azure Blob integration tests"
  end

  @account "ashstorage"
  @account_key Base.encode64(:binary.copy("azurite-test-key", 4))
  @account_key_env "AZURE_STORAGE_ACCOUNT_KEY"
  @container "uploads"
  @port 19_001
  @container_name "ash_storage_azurite_test"
  @service_version "2020-12-06"
  @endpoint_url "http://127.0.0.1:19001/ashstorage"

  @service_opts [
    account: @account,
    container: @container,
    account_key_env: @account_key_env,
    endpoint_url: @endpoint_url
  ]

  use AshStorage.Service.Conformance,
    service: {AzureBlob, Keyword.put(@service_opts, :presigned, true)},
    fetch: &__MODULE__.fetch/1,
    send: &__MODULE__.send_target/2,
    tags: [:azure_integration]

  setup_all do
    previous_account_key = System.get_env(@account_key_env)
    System.put_env(@account_key_env, @account_key)

    on_exit(fn ->
      cleanup_azurite()
      restore_env(@account_key_env, previous_account_key)
    end)

    # Stop any leftover container from a previous run.
    cleanup_azurite()

    # Start Azurite with a deterministic test account/key so SAS signatures are stable.
    case start_azurite() do
      :ok ->
        :ok = wait_for_azurite(30)
        :ok = create_container()
        :ok

      {:error, {status, output}} ->
        cleanup_azurite()

        raise "Could not start Azurite Docker container (exit #{status}): #{String.trim(output)}"
    end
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

  # The conformance suite's `send`: one `PUT` with the target's headers
  def send_target(target, body) do
    with {:ok, response} <-
           Req.put(target.url, body: body, headers: target.headers, retry: false),
         do: {:ok, response.status}
  end

  defp start_azurite do
    case System.cmd(
           "docker",
           [
             "run",
             "-d",
             "--name",
             @container_name,
             "-p",
             "#{@port}:10000",
             "-e",
             "AZURITE_ACCOUNTS=#{@account}:#{@account_key}",
             "mcr.microsoft.com/azure-storage/azurite:3.38.0",
             "azurite-blob",
             "--blobHost",
             "0.0.0.0",
             "--blobPort",
             "10000"
           ],
           stderr_to_stdout: true
         ) do
      {_, 0} -> :ok
      {output, status} -> {:error, {status, output}}
    end
  end

  defp cleanup_azurite do
    System.cmd("docker", ["rm", "-f", @container_name], stderr_to_stdout: true)
    :ok
  end

  defp restore_env(env_var, nil), do: System.delete_env(env_var)
  defp restore_env(env_var, value), do: System.put_env(env_var, value)

  describe "upload/3 and download/2" do
    test "round-trips binary data" do
      key = unique_key()
      assert {:ok, %{}} = AzureBlob.upload(key, source("hello azure"), ctx())
      assert {:ok, "hello azure"} = read(AzureBlob, key, ctx())
    end

    test "round-trips iolist data" do
      key = unique_key()
      assert {:ok, %{}} = AzureBlob.upload(key, source(["hello", " ", "azure"]), ctx())
      assert {:ok, "hello azure"} = read(AzureBlob, key, ctx())
    end

    test "stores a file with its source's content type, whatever the option says" do
      key = unique_key()
      ctx = ctx(content_type: "text/csv")
      assert {:ok, %{}} = AzureBlob.upload(key, source("bytes", content_type: "image/png"), ctx)

      assert {:ok, %{content_type: "image/png"}} = AzureBlob.head(key, ctx)

      # a SAS URL of a service without the option names no type
      {:ok, url} = AzureBlob.url(key, ctx(presigned: true), %AshStorage.Service.UrlOptions{})
      assert {:ok, %{status: 200, headers: headers, body: "bytes"}} = fetch(url)
      assert {"content-type", "image/png"} in headers
    end

    test "round-trips binary data (large)" do
      key = unique_key()
      data = :crypto.strong_rand_bytes(1024 * 1024)
      assert {:ok, %{}} = AzureBlob.upload(key, source(data), ctx())
      assert {:ok, ^data} = read(AzureBlob, key, ctx())
    end

    test "round-trips a source of several chunks" do
      key = unique_key()
      data = :crypto.strong_rand_bytes(200 * 1024)

      assert {:ok, %{}} = AzureBlob.upload(key, source(data), ctx())
      assert {:ok, ^data} = read(AzureBlob, key, ctx())
    end

    test "stream/3 hands over a large blob in more than one chunk" do
      key = unique_key()
      data = :crypto.strong_rand_bytes(20 * 1024 * 1024)
      assert {:ok, %{}} = AzureBlob.upload(key, source(data), ctx())

      assert {:ok, stream} = AzureBlob.stream(key, ctx(), [])
      chunks = Enum.to_list(stream)

      assert length(chunks) > 1
      assert IO.iodata_to_binary(chunks) == data
    end

    test "reads that fill the read pool fail the next read, and not the other requests" do
      key = unique_key()
      data = :crypto.strong_rand_bytes(20 * 1024 * 1024)
      assert {:ok, %{}} = AzureBlob.upload(key, source(data), ctx())

      # The wait is an option of the request, not of the pool: both contexts
      # read on one pool, and only the read that must fail waits briefly.
      ctx = ctx(read_pool_size: 2, read_pool_timeout: 30_000)
      assert {:ok, first} = AzureBlob.stream(key, ctx, [])
      assert {:ok, second} = AzureBlob.stream(key, ctx, [])

      assert {:error, %AshStorage.Error.Unavailable{reason: :pool_timeout}} =
               AzureBlob.stream(key, ctx(read_pool_size: 2, read_pool_timeout: 50), [])

      other = unique_key()
      assert {:ok, %{byte_size: 20_971_520}} = AzureBlob.head(key, ctx)
      assert {:ok, %{}} = AzureBlob.upload(other, source("other"), ctx)
      assert :ok = AzureBlob.delete(other, ctx)

      for stream <- [first, second] do
        assert {:halted, nil} =
                 Enumerable.reduce(stream, {:halt, nil}, fn _, acc -> {:halt, acc} end)
      end

      assert {:ok, ^data} = read(AzureBlob, key, ctx)
    end

    test "stream/3 reads a range of a blob" do
      key = unique_key()
      assert {:ok, %{}} = AzureBlob.upload(key, source("0123456789"), ctx())

      assert {:ok, stream} = AzureBlob.stream(key, ctx(), range: {2, 5})
      assert "2345" == Enum.join(stream)
      assert {:ok, []} = AzureBlob.stream(key, ctx(), range: {10, nil})
    end

    test "download returns not_found for missing key" do
      assert {:error, %AshStorage.Error.NotFound{operation: :stream}} =
               read(AzureBlob, unique_key(), ctx())
    end

    test "round-trips CSV bytes without auto-decoding" do
      key = unique_key()
      csv = "Name,Score\nAlice,95\nBob,87\n"

      assert {:ok, %{}} = AzureBlob.upload(key, source(csv), ctx(content_type: "text/csv"))
      assert {:ok, ^csv} = read(AzureBlob, key, ctx())
    end

    test "round-trips JSON bytes without auto-decoding" do
      key = unique_key()
      json = ~s({"name":"Alice","score":95})

      assert {:ok, %{}} =
               AzureBlob.upload(key, source(json), ctx(content_type: "application/json"))

      assert {:ok, ^json} = read(AzureBlob, key, ctx())
    end

    test "a read gets the stored bytes of JSON, even with the removed decode_body: true" do
      key = unique_key()
      json = ~s({"name":"Alice","score":95})

      assert {:ok, %{}} =
               AzureBlob.upload(key, source(json), ctx(content_type: "application/json"))

      assert {:ok, stream} = AzureBlob.stream(key, ctx(decode_body: true), [])
      assert json == Enum.join(stream)
    end

    test "accepts an upload with the MD5 of its body, and head/2 reports it" do
      key = unique_key()
      data = "checksum-verified payload"
      md5 = Base.encode64(:crypto.hash(:md5, data))
      source = source(data, content_type: "text/plain")

      assert {:ok, %{}} = AzureBlob.upload(key, source, ctx(content_type: "text/plain"))
      assert {:ok, ^data} = read(AzureBlob, key, ctx())

      size = byte_size(data)

      assert {:ok, %{byte_size: ^size, checksum: {:md5, ^md5}, content_type: "text/plain"}} =
               AzureBlob.head(key, ctx())
    end

    test "rejects an upload whose source's checksum doesn't match the body, and stores nothing" do
      key = unique_key()

      assert {:error, %AshStorage.Error.ChecksumMismatch{operation: :upload, algorithm: :sha256}} =
               AzureBlob.upload(key, mismatched_source("actual"), ctx())

      assert {:error, %AshStorage.Error.NotFound{}} = AzureBlob.head(key, ctx())
    end
  end

  describe "delete/2" do
    test "deletes an existing blob" do
      key = unique_key()
      AzureBlob.upload(key, source("data"), ctx())
      assert {:ok, _} = AzureBlob.head(key, ctx())

      assert :ok = AzureBlob.delete(key, ctx())
      assert {:error, %AshStorage.Error.NotFound{}} = AzureBlob.head(key, ctx())
    end

    test "succeeds for missing key" do
      assert :ok = AzureBlob.delete(unique_key(), ctx())
    end
  end

  describe "url/3" do
    test "generates a public URL" do
      key = "folder/my file.txt"

      assert url!(AzureBlob, key, ctx()) ==
               "#{@endpoint_url}/#{@container}/folder/my%20file.txt"
    end

    test "public_base_url set to the container's URL gives the plain URL, prefixed key included" do
      key = "folder/my file.txt"

      for opts <- [[], [prefix: "tenant one/"]] do
        public = ctx([public_base_url: "#{@endpoint_url}/#{@container}/"] ++ opts)
        assert url!(AzureBlob, key, public) == url!(AzureBlob, key, ctx(opts))
      end
    end

    test "generates a SAS URL that works" do
      key = unique_key()
      AzureBlob.upload(key, source("presigned content"), ctx())

      url = url!(AzureBlob, key, ctx(presigned: true))
      assert url =~ "sig="

      assert {:ok, %{status: 200, body: "presigned content"}} = Req.get(url)
    end

    test "SAS URL respects expires_in" do
      key = unique_key()
      AzureBlob.upload(key, source("expiry test"), ctx())

      called_from = DateTime.utc_now() |> DateTime.truncate(:second)
      url = url!(AzureBlob, key, ctx(presigned: true, expires_in: 60))
      called_until = DateTime.utc_now()
      params = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      # `expires_in: 60` from the time of the call, to the second
      {:ok, expiry, 0} = DateTime.from_iso8601(params["se"])
      assert DateTime.compare(expiry, DateTime.add(called_from, 60, :second)) != :lt
      assert DateTime.compare(expiry, DateTime.add(called_until, 60, :second)) != :gt
      assert {:ok, %{status: 200, body: "expiry test"}} = Req.get(url)
    end

    test "a SAS URL with a disposition is answered with it and the content type" do
      key = unique_key()
      AzureBlob.upload(key, source("<b>not here</b>", content_type: "text/html"), ctx())

      url =
        url!(AzureBlob, key, ctx(presigned: true),
          disposition: :attachment,
          filename: "page.html",
          content_type: "text/plain"
        )

      assert {:ok, %{status: 200, headers: headers}} = Req.get(url, decode_body: false)
      assert headers["content-disposition"] == [~s(attachment; filename="page.html")]
      assert ["text/plain" <> _] = headers["content-type"]
    end

    for {name, filename} <- [
          {"a name outside ASCII", "Größe 100%.pdf"},
          {"a name with quotes", ~s(the "final" report.pdf)}
        ] do
      test "a SAS URL for #{name} is answered with the disposition the plugs send" do
        key = unique_key()
        AzureBlob.upload(key, source("report", content_type: "application/pdf"), ctx())
        options = [disposition: :attachment, filename: unquote(filename)]

        url = url!(AzureBlob, key, ctx(presigned: true), options)

        assert {:ok, %{status: 200, headers: headers}} = Req.get(url, decode_body: false)

        assert headers["content-disposition"] ==
                 [UrlOptions.content_disposition(struct!(UrlOptions, options))]
      end
    end

    test "expires_in reaches a context resolved from the blob's row" do
      # Flows that start from a stored blob (custom URL calcs, background
      # workers, etc.) resolve the service from the name on the row. A
      # documented service option that fell back to its default there would
      # give 3600s SAS URLs where `expires_in: 120` is configured.
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [
          configurable:
            {AshStorage.Service.AzureBlob,
             @service_opts |> Keyword.put(:presigned, true) |> Keyword.put(:expires_in, 120)}
        ]
      )

      AshStorage.Service.Test.reset!()

      post =
        AshStorage.Test.ConfigurablePost
        |> Ash.Changeset.for_create(:create, %{title: "expires_in persistence"})
        |> Ash.create!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :avatar, "expires content",
          filename: "expires.txt",
          content_type: "text/plain"
        )

      {:ok, {AzureBlob, ctx}} =
        AshStorage.Pipeline.Service.for_blob(blob, %AshStorage.Pipeline.Scope{})

      url = url!(AzureBlob, blob.key, ctx)

      params = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      {:ok, expires_at, _} = DateTime.from_iso8601(params["se"])
      diff = DateTime.diff(expires_at, DateTime.utc_now(), :second)

      assert diff in 60..240,
             "expected SAS expiry ~120s away, got #{diff}s — :expires_in did not reach the context"
    after
      Application.delete_env(:ash_storage, AshStorage.Test.Blob)
    end
  end

  describe "`Plug.Blobs` redirecting to Azure Blob" do
    test "a redirected URL gives the file, and a part of it" do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [
          configurable:
            {AshStorage.Service.AzureBlob, Keyword.put(@service_opts, :presigned, true)}
        ]
      )

      post =
        AshStorage.Test.ConfigurablePost
        |> Ash.Changeset.for_create(:create, %{title: "redirected"})
        |> Ash.create!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :avatar, "redirected azure content",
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

      assert {:ok, %{status: 200, body: "redirected azure content", headers: headers}} =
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

      assert {:ok, %{}} = AzureBlob.upload(key, source("prefixed data"), prefixed_ctx)
      assert {:ok, "prefixed data"} = read(AzureBlob, key, prefixed_ctx)

      # The actual Azure blob key should be prefixed.
      assert {:ok, "prefixed data"} = read(AzureBlob, "uploads/#{key}", ctx())
    end
  end

  describe "configured SAS tokens" do
    test "work for all operations when the token has the required permissions" do
      key = unique_key()

      sas_ctx =
        @service_opts
        |> Keyword.put(:account_key_env, "MISSING_AZURE_STORAGE_ACCOUNT_KEY")
        |> Keyword.put(:sas_token, blob_sas_token(key, "rcwd"))
        |> Context.new()

      assert {:ok, %{}} = AzureBlob.upload(key, source("sas token content"), sas_ctx)
      assert {:ok, _} = AzureBlob.head(key, sas_ctx)
      assert {:ok, "sas token content"} = read(AzureBlob, key, sas_ctx)
      assert :ok = AzureBlob.delete(key, sas_ctx)
      assert {:error, %AshStorage.Error.NotFound{}} = AzureBlob.head(key, sas_ctx)
    end
  end

  describe "`Plug.Blobs` with Azure Blob" do
    setup do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: {AshStorage.Service.AzureBlob, @service_opts}]
      )

      on_exit(fn -> Application.delete_env(:ash_storage, AshStorage.Test.Blob) end)

      post =
        AshStorage.Test.ConfigurablePost
        |> Ash.Changeset.for_create(:create, %{title: "served"})
        |> Ash.create!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :avatar, "served azure-blob content",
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
      assert conn.resp_body == "served azure-blob content"
    end

    test "returns 404 for a blob whose file is missing", %{blob: blob, path: path} do
      :ok = AzureBlob.delete(blob.key, ctx())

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

  describe "direct_upload/3" do
    defp direct_target(request_opts) do
      key = unique_key()

      request =
        struct!(
          %AshStorage.DirectUpload.Request{
            filename: "f.txt",
            content_type: "text/plain",
            byte_size: 5,
            expires_in: 900
          },
          request_opts
        )

      {:ok, target} = AzureBlob.direct_upload(key, ctx(), request)
      {key, target}
    end

    defp put_direct(target, body) do
      {:ok, %{status: status}} =
        Req.put(target.url, body: body, headers: target.headers, retry: false)

      status
    end

    test "generates a presigned PUT URL that accepts a browser-style upload" do
      {key, target} = direct_target([])

      assert target.headers == %{
               "x-ms-blob-type" => "BlockBlob",
               "x-ms-blob-content-type" => "text/plain"
             }

      assert put_direct(target, "hello") in 200..299
      assert {:ok, "hello"} = read(AzureBlob, key, ctx())
    end

    test "the blob is stored with the declared content type" do
      {key, target} = direct_target(content_type: "image/png")

      {:ok, %{status: status}} =
        Req.put(target.url,
          body: "hello",
          headers: Map.put(target.headers, "content-type", "text/html"),
          retry: false
        )

      assert status in 200..299
      assert {:ok, %{content_type: "image/png"}} = AzureBlob.head(key, ctx())
    end

    test "the service's :cache_control is stored, as by upload/3, and Azure sends it" do
      value = "public, max-age=31536000, immutable"
      with_option = ctx(cache_control: value)

      uploaded = unique_key()
      assert {:ok, %{}} = AzureBlob.upload(uploaded, source("hello"), with_option)

      direct = unique_key()
      request = %AshStorage.DirectUpload.Request{content_type: "text/plain", byte_size: 5}
      {:ok, target} = AzureBlob.direct_upload(direct, with_option, request)
      assert put_direct(target, "hello") in 200..299

      # the URL's service has no option, so what is sent is what was stored
      for key <- [uploaded, direct] do
        assert {:ok, %{status: 200, headers: headers, body: "hello"}} =
                 fetch(url!(AzureBlob, key, ctx(presigned: true)))

        assert {"cache-control", value} in headers
      end

      # a blob stored without one gets the option's by the SAS
      without = unique_key()
      assert {:ok, %{}} = AzureBlob.upload(without, source("hello"), ctx())
      url = url!(AzureBlob, without, ctx(presigned: true, cache_control: value))
      assert {:ok, %{status: 200, headers: headers}} = fetch(url)
      assert {"cache-control", value} in headers
    end

    test "a body that does not match the declared MD5 is refused, and nothing is stored" do
      md5 = Base.encode64(:erlang.md5("hello"))
      {key, target} = direct_target(checksum: {:md5, md5})

      assert target.headers["content-md5"] == md5
      assert put_direct(target, "jello") == 400
      assert {:error, %AshStorage.Error.NotFound{}} = AzureBlob.head(key, ctx())

      assert put_direct(target, "hello") in 200..299
      assert {:ok, %{checksum: {:md5, ^md5}}} = AzureBlob.head(key, ctx())
    end

    test "another x-ms-blob-content-type is stored as sent: the SAS binds no type" do
      {key, target} = direct_target(content_type: "image/png")

      {:ok, %{status: status}} =
        Req.put(target.url,
          body: "hello",
          headers: Map.put(target.headers, "x-ms-blob-content-type", "text/html"),
          retry: false
        )

      assert status in 200..299
      assert {:ok, %{content_type: "text/html"}} = AzureBlob.head(key, ctx())
    end

    test "the SAS takes one Put Blob: a block list, a second upload and properties are refused" do
      md5 = Base.encode64(:erlang.md5("hello"))
      {key, target} = direct_target(checksum: {:md5, md5})
      version = %{"x-ms-version" => @service_version}
      block_id = Base.encode64("block-0001")

      # blocks, the way into a blob whose MD5 property the client sets
      assert {:ok, %{status: 403}} =
               Req.put(target.url <> "&comp=block&blockid=#{URI.encode_www_form(block_id)}",
                 body: "jello",
                 headers: version,
                 retry: false
               )

      assert {:ok, %{status: 403}} =
               Req.put(target.url <> "&comp=blocklist",
                 body:
                   ~s(<?xml version="1.0" encoding="utf-8"?><BlockList><Latest>#{block_id}</Latest></BlockList>),
                 headers: Map.put(version, "x-ms-blob-content-md5", md5),
                 retry: false
               )

      assert {:error, %AshStorage.Error.NotFound{}} = AzureBlob.head(key, ctx())

      assert put_direct(target, "hello") in 200..299

      # a second upload over the first, and new properties, are refused
      assert put_direct(target, "jello") == 403

      assert {:ok, %{status: 403}} =
               Req.put(target.url <> "&comp=properties",
                 headers: Map.put(version, "x-ms-blob-content-md5", md5),
                 retry: false
               )

      assert {:ok, "hello"} = read(AzureBlob, key, ctx())
      assert {:ok, %{checksum: {:md5, ^md5}}} = AzureBlob.head(key, ctx())
    end

    # Azure binds no size: the attach is what compares it
    test "another size than the declared one is stored" do
      {key, target} = direct_target(byte_size: 5)

      assert put_direct(target, "hello, and more") in 200..299
      assert {:ok, %{byte_size: 15}} = AzureBlob.head(key, ctx())
    end

    test "head/2 reports a page or an append blob as not what a target stores" do
      {key, target} = direct_target([])
      assert put_direct(target, "hello") in 200..299
      refute Map.has_key?(elem(AzureBlob.head(key, ctx()), 1), :mismatch)

      for {type, headers} <- [
            {"PageBlob", %{"x-ms-blob-content-length" => "512"}},
            {"AppendBlob", %{}}
          ] do
        {key, target} = direct_target([])

        {:ok, %{status: status}} =
          Req.put(target.url,
            body: "",
            headers: Map.merge(Map.put(target.headers, "x-ms-blob-type", type), headers),
            retry: false
          )

        assert status in 200..299
        assert {:ok, %{mismatch: {:blob_type, "BlockBlob", ^type}}} = AzureBlob.head(key, ctx())
      end
    end
  end

  describe "end-to-end with Operations" do
    setup do
      AshStorage.Service.Test.reset!()
      :ok
    end

    test "attach and load via Azure Blob Storage" do
      # ConfigurablePost names `:configurable`, which config redefines here.
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: {AshStorage.Service.AzureBlob, @service_opts}]
      )

      post =
        AshStorage.Test.ConfigurablePost
        |> Ash.Changeset.for_create(:create, %{title: "azure post"})
        |> Ash.create!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :avatar, "azure file content",
          filename: "azuretest.txt",
          content_type: "text/plain"
        )

      assert blob.filename == "azuretest.txt"
      assert blob.service_name == "configurable"

      # Verify file is actually in Azure Blob Storage.
      assert {:ok, "azure file content"} = read(AzureBlob, blob.key, ctx())

      # Load the attachment via Ash.
      post = Ash.load!(post, avatar: :blob)
      assert post.avatar.blob.key == blob.key

      # URL calculation should return an Azure Blob URL.
      post = Ash.load!(post, :avatar_url)
      assert post.avatar_url == "#{@endpoint_url}/#{@container}/#{blob.key}"

      # SAS URL calculation via config override.
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [
          configurable:
            {AshStorage.Service.AzureBlob, Keyword.put(@service_opts, :presigned, true)}
        ]
      )

      # Re-read the post to clear cached calculations.
      post = Ash.get!(AshStorage.Test.ConfigurablePost, post.id)
      post = Ash.load!(post, :avatar_url)
      assert post.avatar_url =~ "sig="
      assert {:ok, %{status: 200, body: "azure file content"}} = Req.get(post.avatar_url)

      # Purge should remove from Azure Blob Storage, through the service the
      # row names.
      {:ok, _} = AshStorage.Operations.purge(post, :avatar)
      assert {:error, %AshStorage.Error.NotFound{}} = AzureBlob.head(blob.key, ctx())
    after
      Application.delete_env(:ash_storage, AshStorage.Test.Blob)
    end

    test "a literal :account_key carries a purge that starts from the row" do
      # The row holds only the service's name, so a flow that starts from it
      # uses the definition as configured, literal credentials included.
      # Pointing :account_key_env at a missing variable proves the literal one
      # is used.
      missing_env = "MISSING_AZURE_KEY_FOR_TEST_#{System.unique_integer([:positive])}"
      System.delete_env(missing_env)

      literal_opts =
        @service_opts
        |> Keyword.delete(:account_key_env)
        |> Keyword.put(:account_key, @account_key)
        |> Keyword.put(:account_key_env, missing_env)

      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: {AshStorage.Service.AzureBlob, literal_opts}]
      )

      post =
        AshStorage.Test.ConfigurablePost
        |> Ash.Changeset.for_create(:create, %{title: "literal cred post"})
        |> Ash.create!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :avatar, "literal cred content",
          filename: "literal.txt",
          content_type: "text/plain"
        )

      assert {:ok, "literal cred content"} = read(AzureBlob, blob.key, ctx())
      refute inspect(blob) =~ @account_key

      # :purge_blob refuses a blob an attachment still references, so detach
      # first; that leaves the blob and its file in place.
      {:ok, _} = AshStorage.Operations.detach(post, :avatar)

      # Calling :purge_blob directly drives the same code path AshOban would.
      assert :ok = Ash.destroy(blob, action: :purge_blob)
      assert {:error, %AshStorage.Error.NotFound{}} = AzureBlob.head(blob.key, ctx())
    after
      Application.delete_env(:ash_storage, AshStorage.Test.Blob)
    end

    # Prepares a direct upload of ConfigurablePost's avatar on Azure, and
    # attaches its signed id to a new post
    defp prepare_avatar(opts) do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: {AshStorage.Service.AzureBlob, @service_opts}]
      )

      {:ok, upload} =
        AshStorage.Operations.prepare_direct_upload(
          AshStorage.Test.ConfigurablePost,
          :avatar,
          Keyword.merge([filename: "direct.txt", content_type: "text/plain"], opts)
        )

      {upload, AshStorage.Test.Helpers.prepared_blob!(upload, AshStorage.Test.Blob)}
    end

    defp attach_avatar(upload) do
      AshStorage.Test.ConfigurablePost
      |> Ash.create!(%{title: "direct upload post"})
      |> Ash.Changeset.for_update(:attach_avatar_blob, %{avatar_blob_id: upload.signed_blob_id})
      |> Ash.update()
    end

    defp refused!(result, blob) do
      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.InvalidArgument{} = error]}} =
               result

      assert {:error, %AshStorage.Error.NotFound{}} = AzureBlob.head(blob.key, ctx())

      assert %{state: :pending} =
               Ash.get!(AshStorage.Test.Blob, blob.id, action: :read_blobs, authorize?: false)

      error.vars
    end

    test "an upload of another size than the declared one is refused at the attach, and deleted" do
      {upload, blob} = prepare_avatar(byte_size: 5)

      assert {:ok, %{status: status}} =
               Req.put(upload.url, body: "hello, and more", headers: upload.headers, retry: false)

      assert status in 200..299

      assert refused!(attach_avatar(upload), blob) == [
               reason: :byte_size,
               expected: 5,
               actual: 15
             ]

      # the target takes the right file once the other is deleted, and the
      # same signed id attaches it
      assert {:ok, %{status: status}} =
               Req.put(upload.url, body: "hello", headers: upload.headers, retry: false)

      assert status in 200..299
      assert {:ok, _} = attach_avatar(upload)
    after
      Application.delete_env(:ash_storage, AshStorage.Test.Blob)
    end

    test "an upload stored with another content type is refused at the attach, and deleted" do
      {upload, blob} = prepare_avatar(byte_size: 5)

      assert {:ok, %{status: status}} =
               Req.put(upload.url,
                 body: "hello",
                 headers: Map.put(upload.headers, "x-ms-blob-content-type", "text/html"),
                 retry: false
               )

      assert status in 200..299

      assert refused!(attach_avatar(upload), blob) == [
               reason: :content_type,
               expected: "text/plain",
               actual: "text/html"
             ]
    after
      Application.delete_env(:ash_storage, AshStorage.Test.Blob)
    end

    # The SAS lets a client create a page or an append blob in place of the
    # block blob the target names, and set its MD5 property to the declared
    # one: the attach refuses it whatever the property says
    test "a page blob or an append blob that names the declared MD5 is refused at the attach" do
      md5 = Base.encode64(:erlang.md5("hello"))

      for {type, byte_size, headers} <- [
            {"PageBlob", 512, %{"x-ms-blob-content-length" => "512"}},
            {"AppendBlob", 0, %{}}
          ] do
        {upload, blob} = prepare_avatar(byte_size: byte_size, checksum: "md5:" <> md5)

        headers =
          upload.headers
          |> Map.delete("content-md5")
          |> Map.merge(headers)
          |> Map.merge(%{"x-ms-blob-type" => type, "x-ms-blob-content-md5" => md5})

        assert {:ok, %{status: status}} =
                 Req.put(upload.url, body: "", headers: headers, retry: false)

        assert status in 200..299
        assert {:ok, %{checksum: {:md5, ^md5}}} = AzureBlob.head(blob.key, ctx())

        assert refused!(attach_avatar(upload), blob) == [
                 reason: :blob_type,
                 expected: "BlockBlob",
                 actual: type
               ]
      end
    after
      Application.delete_env(:ash_storage, AshStorage.Test.Blob)
    end

    # The SAS lets a client copy a blob it holds, whose MD5 property it set
    # to the declared MD5, to the target's blob: the copy carries
    # `x-ms-copy-id`, and the attach refuses it
    test "a copy of a blob whose MD5 property names the declared MD5 is refused at the attach" do
      md5 = Base.encode64(:erlang.md5("hello"))
      source_key = unique_key()
      {:ok, _} = AzureBlob.upload(source_key, source("jello"), ctx())

      source_url =
        "#{@endpoint_url}/#{@container}/#{source_key}?" <> blob_sas_token(source_key, "rw")

      assert {:ok, %{status: 200}} =
               Req.put(source_url <> "&comp=properties",
                 body: "",
                 headers: %{"x-ms-version" => @service_version, "x-ms-blob-content-md5" => md5},
                 retry: false
               )

      assert {:ok, %{checksum: {:md5, ^md5}}} = AzureBlob.head(source_key, ctx())

      {upload, blob} =
        prepare_avatar(byte_size: 5, content_type: "text/plain", checksum: "md5:" <> md5)

      assert {:ok, %{status: status}} =
               Req.put(upload.url,
                 body: "",
                 headers: %{
                   "x-ms-version" => @service_version,
                   "x-ms-copy-source" => source_url,
                   "x-ms-requires-sync" => "true"
                 },
                 retry: false
               )

      assert status in 200..299
      assert {:ok, "jello"} = read(AzureBlob, blob.key, ctx())

      assert {:ok, %{byte_size: 5, checksum: {:md5, ^md5}, mismatch: {:copy_id, nil, copy_id}}} =
               AzureBlob.head(blob.key, ctx())

      assert refused!(attach_avatar(upload), blob) == [
               reason: :copy_id,
               expected: nil,
               actual: copy_id
             ]
    after
      Application.delete_env(:ash_storage, AshStorage.Test.Blob)
    end

    test "direct upload flow via Azure Blob Storage" do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: {AshStorage.Service.AzureBlob, @service_opts}]
      )

      # Step 1: Prepare direct upload — creates blob, gets SAS URL and headers.
      {:ok,
       %AshStorage.DirectUpload{
         signed_blob_id: signed_id,
         url: upload_url,
         method: :put,
         headers: headers
       } = upload} =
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
      assert upload_url =~ "sig="
      assert headers["x-ms-blob-type"] == "BlockBlob"

      # Step 2: Client uploads directly to Azure using the SAS-signed PUT URL.
      assert {:ok, %{status: status}} =
               Req.put(upload_url, body: "direct content", headers: headers)

      assert status in 200..299

      # Step 3: Create record and attach the blob.
      post =
        AshStorage.Test.ConfigurablePost
        |> Ash.Changeset.for_create(:create, %{title: "direct upload post"})
        |> Ash.create!()

      post =
        post
        |> Ash.Changeset.for_update(:attach_avatar_blob, %{avatar_blob_id: signed_id})
        |> Ash.update!()

      # Verify file is actually in Azure Blob Storage.
      assert {:ok, "direct content"} = read(AzureBlob, blob.key, ctx())

      # Verify loadable via Ash.
      post = Ash.load!(post, avatar: :blob)
      assert post.avatar.blob.filename == "direct.txt"
    after
      Application.delete_env(:ash_storage, AshStorage.Test.Blob)
    end
  end

  # -- Helpers --

  defp unique_key do
    "test/#{System.unique_integer([:positive])}-#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"
  end

  defp wait_for_azurite(0), do: {:error, :timeout}

  defp wait_for_azurite(attempts) do
    case :gen_tcp.connect(~c"127.0.0.1", @port, [:binary, active: false], 1000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        :ok

      _ ->
        Process.sleep(1000)
        wait_for_azurite(attempts - 1)
    end
  end

  defp create_container(attempts \\ 30)
  defp create_container(0), do: {:error, :timeout}

  defp create_container(attempts) do
    url = "#{@endpoint_url}/#{@container}?restype=container"

    case Req.put(url, headers: shared_key_headers(), body: "") do
      {:ok, %{status: status}} when status in [201, 202, 409] ->
        :ok

      _ ->
        Process.sleep(1000)
        create_container(attempts - 1)
    end
  end

  defp shared_key_headers do
    date = Calendar.strftime(DateTime.utc_now(), "%a, %d %b %Y %H:%M:%S GMT")

    canonicalized_headers =
      "x-ms-date:#{date}\nx-ms-version:#{@service_version}\n"

    # Azurite uses path-style URLs, so the account appears both as the signing
    # account and as the first path segment.
    canonicalized_resource = "/#{@account}/#{@account}/#{@container}\nrestype:container"

    string_to_sign =
      [
        "PUT",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        canonicalized_headers <> canonicalized_resource
      ]
      |> Enum.join("\n")

    signature =
      :crypto.mac(:hmac, :sha256, Base.decode64!(@account_key), string_to_sign)
      |> Base.encode64()

    %{
      "authorization" => "SharedKey #{@account}:#{signature}",
      "x-ms-date" => date,
      "x-ms-version" => @service_version
    }
  end

  defp blob_sas_token(key, permissions) do
    protocol = "https,http"
    expiry_time = DateTime.utc_now() |> DateTime.add(3600, :second) |> format_time()
    canonicalized_resource = "/blob/#{@account}/#{@container}/#{key}"

    string_to_sign =
      [
        permissions,
        "",
        expiry_time,
        canonicalized_resource,
        "",
        "",
        protocol,
        @service_version,
        "b",
        "",
        "",
        "",
        "",
        "",
        "",
        ""
      ]
      |> Enum.join("\n")

    signature =
      :crypto.mac(:hmac, :sha256, Base.decode64!(@account_key), string_to_sign)
      |> Base.encode64()

    [
      {"sv", @service_version},
      {"spr", protocol},
      {"se", expiry_time},
      {"sr", "b"},
      {"sp", permissions},
      {"sig", signature}
    ]
    |> URI.encode_query()
  end

  defp format_time(%DateTime{} = datetime) do
    datetime
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
  end
end
