defmodule AshStorage.Service.AzureBlobTest do
  use ExUnit.Case, async: true

  import AshStorage.Test.CompileError, only: [compile_services: 2, validate_services: 2]
  import AshStorage.Test.Helpers, only: [source: 1, source: 2, read: 3, url!: 3, url!: 4]

  alias AshStorage.Error.Invalid
  alias AshStorage.Service.AzureBlob
  alias AshStorage.Service.Context
  alias AshStorage.Service.UrlOptions

  @account "myaccount"
  @container "uploads"
  @account_key Base.encode64("test account key")

  describe "url/3" do
    test "generates an unsigned public URL" do
      ctx = Context.new(account: @account, container: @container)

      assert url!(AzureBlob, "folder/my file.txt", ctx) ==
               "https://myaccount.blob.core.windows.net/uploads/folder/my%20file.txt"
    end

    test "applies prefixes before encoding URLs" do
      ctx = Context.new(account: @account, container: @container, prefix: "tenant one/")

      assert url!(AzureBlob, "folder/my file.txt", ctx) ==
               "https://myaccount.blob.core.windows.net/uploads/tenant%20one/folder/my%20file.txt"
    end

    test "treats an empty prefix as no prefix" do
      ctx = Context.new(account: @account, container: @container, prefix: "")

      assert url!(AzureBlob, "folder/blob.txt", ctx) ==
               "https://myaccount.blob.core.windows.net/uploads/folder/blob.txt"
    end

    test "uses custom endpoint URLs" do
      ctx =
        Context.new(
          account: "devstoreaccount1",
          container: @container,
          endpoint_url: "http://127.0.0.1:10000/devstoreaccount1"
        )

      assert url!(AzureBlob, "folder/blob.txt", ctx) ==
               "http://127.0.0.1:10000/devstoreaccount1/uploads/folder/blob.txt"
    end

    test "trims trailing slashes from custom endpoint URLs" do
      ctx =
        Context.new(
          account: "devstoreaccount1",
          container: @container,
          endpoint_url: "http://127.0.0.1:10000/devstoreaccount1/"
        )

      assert url!(AzureBlob, "folder/blob.txt", ctx) ==
               "http://127.0.0.1:10000/devstoreaccount1/uploads/folder/blob.txt"
    end

    test "public_base_url is joined with the prefix and the key, without the container" do
      for {base_url, prefix, key, url} <- [
            {"https://cdn.example.com", nil, "k.txt", "https://cdn.example.com/k.txt"},
            {"https://cdn.example.com/", nil, "k.txt", "https://cdn.example.com/k.txt"},
            {"https://cdn.example.com/files/", "uploads/", "a/b.txt",
             "https://cdn.example.com/files/uploads/a/b.txt"},
            {"https://cdn.example.com", "tenant one/", "é ?#%.txt",
             "https://cdn.example.com/tenant%20one/%C3%A9%20%3F%23%25.txt"},
            {"", nil, "k.txt", "https://myaccount.blob.core.windows.net/uploads/k.txt"},
            {nil, nil, "k.txt", "https://myaccount.blob.core.windows.net/uploads/k.txt"}
          ] do
        ctx =
          Context.new(
            account: @account,
            container: @container,
            prefix: prefix,
            public_base_url: base_url
          )

        assert url!(AzureBlob, key, ctx) == url
      end
    end

    test "public_base_url is not used for a SAS URL nor for a direct upload" do
      opts = [
        account: @account,
        container: @container,
        account_key: @account_key,
        public_base_url: "https://cdn.example.com"
      ]

      blob_url = "https://myaccount.blob.core.windows.net/uploads/k.txt?"
      ctx = Context.new(opts)

      assert AzureBlob |> url!("k.txt", %{ctx | service_opts: [presigned: true] ++ opts}) =~
               blob_url

      assert {:ok, %{url: url}} =
               AzureBlob.direct_upload("k.txt", ctx, %AshStorage.DirectUpload.Request{})

      assert String.starts_with?(url, blob_url)
    end

    test "generates a SAS URL from an account key" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          account_key: @account_key,
          presigned: true,
          expires_in: 60
        )

      called_from = DateTime.utc_now() |> DateTime.truncate(:second)
      url = url!(AzureBlob, "folder/my file.txt", ctx)
      called_until = DateTime.utc_now()
      uri = URI.parse(url)
      params = URI.decode_query(uri.query)

      assert uri.scheme == "https"
      assert uri.host == "myaccount.blob.core.windows.net"
      assert uri.path == "/uploads/folder/my%20file.txt"
      assert params["sv"] == "2020-12-06"
      assert params["spr"] == "https"
      assert params["sr"] == "b"
      assert params["sp"] == "r"

      # `expires_in: 60` from the time of the call, to the second
      {:ok, expiry, 0} = DateTime.from_iso8601(params["se"])
      assert DateTime.compare(expiry, DateTime.add(called_from, 60, :second)) != :lt
      assert DateTime.compare(expiry, DateTime.add(called_until, 60, :second)) != :gt

      assert params["sig"] ==
               expected_signature(
                 "r",
                 params["se"],
                 "/blob/myaccount/uploads/folder/my file.txt",
                 "https"
               )
    end

    test "`expires_in` of the URL options shortens the URL's life and never lengthens it" do
      lifetime = fn service_opts, options ->
        ctx =
          Context.new(
            [account: @account, container: @container, account_key: @account_key, presigned: true] ++
              service_opts
          )

        called_from = DateTime.utc_now() |> DateTime.truncate(:second)
        url = url!(AzureBlob, "k", ctx, options)
        params = URI.decode_query(URI.parse(url).query)
        {:ok, expiry, 0} = DateTime.from_iso8601(params["se"])
        DateTime.diff(expiry, called_from)
      end

      # to the second the call is made in
      assert lifetime.([], []) in 3600..3601
      assert lifetime.([], expires_in: 90) in 90..91
      assert lifetime.([], expires_in: 7200) in 3600..3601
      assert lifetime.([expires_in: 600], expires_in: 90) in 90..91
      assert lifetime.([expires_in: 600], expires_in: 3600) in 600..601
    end

    test "a SAS URL carries the service's :cache_control as rscc" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          account_key: @account_key,
          presigned: true,
          cache_control: "public, max-age=60"
        )

      params = AzureBlob |> url!("k", ctx) |> URI.parse() |> Map.fetch!(:query)
      assert URI.decode_query(params)["rscc"] == "public, max-age=60"
    end

    test "a configured SAS token gives no URL with an `expires_in`, and one without" do
      sas_token = "?sv=2020-12-06&sp=r&sig=configured-signature"

      ctx =
        Context.new(
          account: @account,
          container: @container,
          sas_token: sas_token,
          presigned: true
        )

      assert {:error,
              %AshStorage.Error.Unsupported{
                operation: :url,
                key: "blob.txt",
                reason: :expires_in_with_sas_token
              } = error} = AzureBlob.url("blob.txt", ctx, %UrlOptions{expires_in: 90})

      refute inspect(error) =~ "configured-signature"
      refute Exception.message(error) =~ "configured-signature"

      assert url!(AzureBlob, "blob.txt", ctx) ==
               "https://myaccount.blob.core.windows.net/uploads/blob.txt" <> sas_token

      # an unsigned URL does not expire, and ignores it
      unsigned = Context.new(account: @account, container: @container, sas_token: sas_token)

      assert url!(AzureBlob, "blob.txt", unsigned, expires_in: 90) ==
               "https://myaccount.blob.core.windows.net/uploads/blob.txt"
    end

    test "includes the URL options' response headers in SAS signatures" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          account_key: @account_key,
          presigned: true
        )

      url =
        url!(AzureBlob, "photo.png", ctx,
          content_type: "image/png",
          disposition: :attachment,
          filename: "photo.png"
        )

      params = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert params["rsct"] == "image/png"
      assert params["rscd"] == ~s(attachment; filename="photo.png")

      assert params["sig"] ==
               expected_signature(
                 "r",
                 params["se"],
                 "/blob/myaccount/uploads/photo.png",
                 "https",
                 %{"rscd" => ~s(attachment; filename="photo.png"), "rsct" => "image/png"}
               )
    end

    test "uses configured SAS tokens" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          sas_token: "?sv=2020-12-06&sp=r&sig=abc123",
          presigned: true
        )

      assert url!(AzureBlob, "blob.txt", ctx) ==
               "https://myaccount.blob.core.windows.net/uploads/blob.txt?sv=2020-12-06&sp=r&sig=abc123"
    end

    test "a forced download replaces a configured :content_disposition" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          account_key: @account_key,
          presigned: true,
          content_disposition: "inline"
        )

      params =
        AzureBlob
        |> url!("photo.png", ctx, disposition: :attachment, filename: "photo.png")
        |> URI.parse()
        |> Map.fetch!(:query)
        |> URI.decode_query()

      assert params["rscd"] == ~s(attachment; filename="photo.png")
    end

    test "URL options without a disposition are hints and leave the configured headers" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          account_key: @account_key,
          presigned: true,
          content_disposition: "inline",
          content_type: "text/plain"
        )

      params =
        AzureBlob
        |> url!("photo.png", ctx, filename: "other.png", content_type: "image/png")
        |> URI.parse()
        |> Map.fetch!(:query)
        |> URI.decode_query()

      assert params["rscd"] == "inline"
      assert params["rsct"] == "text/plain"
    end

    test "is Invalid when a presigned URL lacks credentials" do
      ctx = Context.new(account: @account, container: @container, presigned: true)

      assert {:error, %Invalid{operation: :url, key: "blob.txt", reason: :missing_credentials}} =
               AzureBlob.url("blob.txt", ctx, %UrlOptions{})
    end

    test "is Invalid when the configured account key is not valid base64" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          account_key: "not-base-64!!!",
          presigned: true
        )

      assert {:error, %Invalid{operation: :url, reason: :invalid_account_key}} =
               AzureBlob.url("blob.txt", ctx, %UrlOptions{})
    end

    test "grants :url_disposition when presigned with an account key, not with a SAS token" do
      base = [account: @account, container: @container]

      assert :url_disposition in AzureBlob.capabilities(
               Context.new(base ++ [account_key: @account_key, presigned: true])
             )

      refute :url_disposition in AzureBlob.capabilities(Context.new(base))

      refute :url_disposition in AzureBlob.capabilities(
               Context.new(base ++ [sas_token: "?sv=2020-12-06&sp=r&sig=abc", presigned: true])
             )
    end

    test "respects custom :service_version in SAS signatures" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          account_key: @account_key,
          presigned: true,
          service_version: "2021-12-02"
        )

      params =
        url!(AzureBlob, "blob.txt", ctx)
        |> URI.parse()
        |> Map.fetch!(:query)
        |> URI.decode_query()

      assert params["sv"] == "2021-12-02"
    end

    test "respects an explicit :signed_protocol override" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          account_key: @account_key,
          presigned: true,
          signed_protocol: "https,http"
        )

      params =
        url!(AzureBlob, "blob.txt", ctx)
        |> URI.parse()
        |> Map.fetch!(:query)
        |> URI.decode_query()

      assert params["spr"] == "https,http"
    end
  end

  describe "the Content-Disposition of a SAS URL" do
    defp signed_disposition(ctx_opts, options) do
      ctx =
        Context.new(
          [account: @account, container: @container, account_key: @account_key, presigned: true] ++
            ctx_opts
        )

      params =
        AzureBlob
        |> url!("files/a.bin", ctx, options)
        |> URI.parse()
        |> Map.fetch!(:query)
        |> URI.decode_query()

      # the value in the query is the one the signature covers
      assert params["sig"] ==
               expected_signature(
                 "r",
                 params["se"],
                 "/blob/myaccount/uploads/files/a.bin",
                 "https",
                 Map.take(params, ["rscd", "rsct"])
               )

      params["rscd"]
    end

    for {name, filename} <- [
          {"a plain name", "report.pdf"},
          {"a name outside ASCII", "Größe 100%.pdf"},
          {"a name with quotes, a backslash and CR/LF", ~s(a"b\\c\r\nd.txt)},
          {"a name with path separators", "../../etc/passwd"},
          {"a name over 255 characters", String.duplicate("a", 300) <> ".txt"}
        ] do
      test "#{name} is sent as UrlOptions.content_disposition/1 gives it" do
        options = [disposition: :attachment, filename: unquote(filename)]

        assert signed_disposition([], options) ==
                 UrlOptions.content_disposition(struct!(UrlOptions, options))
      end
    end

    test "the service's :disposition and :filename are built the same way" do
      assert signed_disposition([disposition: :inline, filename: "Größe.pdf"], []) ==
               UrlOptions.content_disposition(%UrlOptions{
                 disposition: :inline,
                 filename: "Größe.pdf"
               })
    end

    test "a configured :content_disposition is sent as it is written" do
      assert signed_disposition([content_disposition: ~s(attachment; filename="x y")], []) ==
               ~s(attachment; filename="x y")
    end

    test "a service :disposition other than :inline or :attachment is refused" do
      assert_raise ArgumentError, ~r/:disposition must be :inline or :attachment/, fn ->
        signed_disposition([disposition: "attachment; size=1"], [])
      end
    end
  end

  describe "credential resolution" do
    @env_account_key "AZURE_TEST_ACCOUNT_KEY_#{System.unique_integer([:positive])}"
    @env_sas_token "AZURE_TEST_SAS_TOKEN_#{System.unique_integer([:positive])}"

    setup do
      System.delete_env(@env_account_key)
      System.delete_env(@env_sas_token)

      on_exit(fn ->
        System.delete_env(@env_account_key)
        System.delete_env(@env_sas_token)
      end)

      :ok
    end

    test "reads :account_key from the configured env var" do
      System.put_env(@env_account_key, @account_key)

      ctx =
        Context.new(
          account: @account,
          container: @container,
          account_key_env: @env_account_key,
          presigned: true
        )

      url = url!(AzureBlob, "blob.txt", ctx)
      params = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert params["sig"] ==
               expected_signature("r", params["se"], "/blob/myaccount/uploads/blob.txt", "https")
    end

    test "treats an empty env var account key as missing" do
      System.put_env(@env_account_key, "")

      ctx =
        Context.new(
          account: @account,
          container: @container,
          account_key_env: @env_account_key,
          presigned: true
        )

      assert {:error, %Invalid{reason: :missing_credentials}} =
               AzureBlob.url("blob.txt", ctx, %UrlOptions{})
    end

    test "reads :sas_token from the configured env var" do
      System.put_env(@env_sas_token, "?sv=2020-12-06&sp=r&sig=envtoken")

      ctx =
        Context.new(
          account: @account,
          container: @container,
          sas_token_env: @env_sas_token,
          presigned: true
        )

      assert url!(AzureBlob, "blob.txt", ctx) =~ "sig=envtoken"
      refute :direct_upload in AzureBlob.capabilities(ctx)

      assert {:error, %AshStorage.Error.Unsupported{reason: :sas_token_configured}} =
               AzureBlob.direct_upload("blob.txt", ctx, %AshStorage.DirectUpload.Request{})
    end

    test "ignores empty env var SAS tokens and falls through to account key" do
      System.put_env(@env_sas_token, "")

      ctx =
        Context.new(
          account: @account,
          container: @container,
          account_key: @account_key,
          sas_token_env: @env_sas_token,
          presigned: true
        )

      params =
        url!(AzureBlob, "blob.txt", ctx)
        |> URI.parse()
        |> Map.fetch!(:query)
        |> URI.decode_query()

      assert params["sig"] ==
               expected_signature("r", params["se"], "/blob/myaccount/uploads/blob.txt", "https")

      assert :direct_upload in AzureBlob.capabilities(ctx)
    end
  end

  describe "direct_upload/3" do
    test "generates a presigned PUT URL that names the declared type" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          account_key: @account_key,
          content_type: "text/plain"
        )

      assert {:ok, %{url: url, method: :put, headers: headers}} =
               AzureBlob.direct_upload(
                 "folder/photo.png",
                 ctx,
                 %AshStorage.DirectUpload.Request{content_type: "image/png", byte_size: 5}
               )

      params = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      # create only: no block list, no second upload, no properties
      assert params["sp"] == "c"
      assert params["sr"] == "b"

      # the service's `:content_type` is for upload/3 only
      assert headers == %{
               "x-ms-blob-type" => "BlockBlob",
               "x-ms-blob-content-type" => "image/png"
             }
    end

    test "the target names the service's :cache_control" do
      opts = [account: @account, container: @container, account_key: @account_key]
      value = "public, max-age=60"
      request = %AshStorage.DirectUpload.Request{content_type: "image/png"}

      assert {:ok, %{headers: headers}} =
               AzureBlob.direct_upload("k", Context.new([cache_control: value] ++ opts), request)

      assert headers == %{
               "x-ms-blob-type" => "BlockBlob",
               "x-ms-blob-content-type" => "image/png",
               "x-ms-blob-cache-control" => value
             }
    end

    test "the target expires when its SAS does, and names and verifies a declared MD5" do
      ctx = Context.new(account: @account, container: @container, account_key: @account_key)
      md5 = Base.encode64(:erlang.md5("hello"))
      request = %AshStorage.DirectUpload.Request{checksum: {:md5, md5}}

      assert {:ok,
              %AshStorage.DirectUpload.Target{
                url: url,
                headers: %{"content-md5" => ^md5},
                expires_at: %DateTime{} = expires_at,
                checksum_algorithm: :md5
              }} = AzureBlob.direct_upload("blob.txt", ctx, request)

      params = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert DateTime.to_iso8601(expires_at) == params["se"]
      assert DateTime.diff(expires_at, DateTime.utc_now()) in 890..900

      sha256 = Base.encode64(:crypto.hash(:sha256, "hello"))

      assert {:ok, %AshStorage.DirectUpload.Target{headers: headers, checksum_algorithm: nil}} =
               AzureBlob.direct_upload("blob.txt", ctx, %{request | checksum: {:sha256, sha256}})

      refute Map.has_key?(headers, "content-md5")

      assert {:ok, %AshStorage.DirectUpload.Target{checksum_algorithm: nil}} =
               AzureBlob.direct_upload("blob.txt", ctx, %AshStorage.DirectUpload.Request{})
    end

    test "the SAS lives as long as the request says, not :direct_upload_expires_in" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          account_key: @account_key,
          direct_upload_expires_in: 3_600
        )

      assert {:ok, %{url: url, expires_at: expires_at}} =
               AzureBlob.direct_upload(
                 "blob.txt",
                 ctx,
                 %AshStorage.DirectUpload.Request{expires_in: 120}
               )

      params = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert DateTime.to_iso8601(expires_at) == params["se"]
      assert DateTime.diff(expires_at, DateTime.utc_now()) in 110..120
    end

    test "is refused with a configured SAS token, which the target would carry" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          account_key: @account_key,
          sas_token: "?sv=2020-12-06&sp=cw&sig=abc123"
        )

      refute :direct_upload in AzureBlob.capabilities(ctx)

      assert {:error,
              %AshStorage.Error.Unsupported{
                operation: :direct_upload,
                capability: :direct_upload,
                reason: :sas_token_configured
              } = error} =
               AzureBlob.direct_upload("blob.txt", ctx, %AshStorage.DirectUpload.Request{})

      refute Exception.message(error) =~ "abc123"
    end

    test "allows http endpoints by default for Azurite" do
      ctx =
        Context.new(
          account: "devstoreaccount1",
          container: @container,
          account_key: @account_key,
          endpoint_url: "http://127.0.0.1:10000/devstoreaccount1"
        )

      assert {:ok, %{url: url}} =
               AzureBlob.direct_upload(
                 "folder/photo.png",
                 ctx,
                 %AshStorage.DirectUpload.Request{}
               )

      uri = URI.parse(url)
      params = URI.decode_query(uri.query)

      assert uri.scheme == "http"
      assert uri.path == "/devstoreaccount1/uploads/folder/photo.png"
      assert params["spr"] == "https,http"
    end

    test "returns an error without credentials" do
      ctx = Context.new(account: @account, container: @container)

      assert {:error,
              %AshStorage.Error.Invalid{
                operation: :direct_upload,
                key: "blob.txt",
                reason: :missing_credentials
              }} = AzureBlob.direct_upload("blob.txt", ctx, %AshStorage.DirectUpload.Request{})
    end
  end

  describe "configured SAS token permissions" do
    test "upload/3 fails fast when the configured token lacks create/write" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          sas_token: "?sv=2020-12-06&sp=r&sig=abc123"
        )

      assert {:error,
              %AshStorage.Error.Invalid{reason: {:sas_missing_permissions, details}} = error} =
               AzureBlob.upload("blob.txt", source("data"), ctx)

      assert details[:required] == "cw"
      assert details[:granted] == "r"
      assert details[:missing] in ["cw", "wc"]
      assert Exception.message(error) =~ "sas_missing_permissions"
    end

    test "url/3 is Invalid when the presign token lacks read" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          sas_token: "?sv=2020-12-06&sp=cw&sig=abc123",
          presigned: true
        )

      assert {:error, %Invalid{operation: :url, reason: {:sas_missing_permissions, _}}} =
               AzureBlob.url("blob.txt", ctx, %UrlOptions{})
    end

    test "tokens with broader permissions are accepted for narrower operations" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          sas_token: "?sv=2020-12-06&sp=racwdl&sig=abc123",
          presigned: true
        )

      assert url!(AzureBlob, "blob.txt", ctx) =~ "sp=racwdl"
    end

    test "tokens without an `sp` parameter fall through to Azure" do
      ctx =
        Context.new(
          account: @account,
          container: @container,
          sas_token: "?sv=2020-12-06&sig=abc123",
          presigned: true
        )

      assert url!(AzureBlob, "blob.txt", ctx) =~ "sig=abc123"
    end
  end

  describe "HTTP storage operations" do
    setup do
      start_mock_azure()
    end

    test "upload, head, download and delete round-trip through HTTP", %{
      endpoint_url: endpoint_url,
      server_state: server_state
    } do
      ctx = http_context(endpoint_url)
      key = "folder/hello.txt"

      assert {:ok, %{}} = AzureBlob.upload(key, source("hello azure"), ctx)
      # the mock answers with the Content-MD5 the upload sent
      md5 = Base.encode64(:erlang.md5("hello azure"))

      assert {:ok, %{byte_size: _, checksum: {:md5, ^md5}, content_type: _}} =
               AzureBlob.head(key, ctx)

      assert {:ok, "hello azure"} = read(AzureBlob, key, ctx)
      assert :ok = AzureBlob.delete(key, ctx)
      assert {:error, %AshStorage.Error.NotFound{operation: :head}} = AzureBlob.head(key, ctx)

      assert {:error, %AshStorage.Error.NotFound{operation: :stream, key: ^key}} =
               read(AzureBlob, key, ctx)

      [put_request, head_request, get_request, delete_request, missing_head, missing_get] =
        recorded_requests(server_state)

      assert put_request.method == "PUT"
      assert put_request.path == "/devstoreaccount1/uploads/folder/hello.txt"
      assert put_request.query["sp"] == "cw"
      assert put_request.headers["x-ms-blob-type"] == "BlockBlob"
      assert put_request.headers["x-ms-version"] == "2020-12-06"
      assert put_request.body == "hello azure"

      assert head_request.method == "HEAD"
      assert head_request.query["sp"] == "r"

      assert get_request.method == "GET"
      assert get_request.query["sp"] == "r"

      assert delete_request.method == "DELETE"
      assert delete_request.query["sp"] == "d"

      assert missing_head.method == "HEAD"
      assert missing_get.method == "GET"
    end

    test "direct upload URL works with returned headers", %{endpoint_url: endpoint_url} do
      ctx = http_context(endpoint_url)

      assert {:ok, %{url: url, method: :put, headers: headers}} =
               AzureBlob.direct_upload(
                 "direct/photo.png",
                 ctx,
                 %AshStorage.DirectUpload.Request{content_type: "image/png"}
               )

      assert headers["x-ms-blob-type"] == "BlockBlob"
      assert headers["x-ms-blob-content-type"] == "image/png"
      assert {:ok, %{status: 201}} = Req.put(url, body: "image data", headers: headers)
      assert {:ok, "image data"} = read(AzureBlob, "direct/photo.png", ctx)
    end

    test "sends the configured x-ms-version header on every request", %{
      endpoint_url: endpoint_url,
      server_state: server_state
    } do
      ctx = http_context(endpoint_url, service_version: "2021-12-02")
      key = "version/blob.txt"

      {:ok, _} = AzureBlob.upload(key, source("data"), ctx)
      {:ok, _} = read(AzureBlob, key, ctx)
      {:ok, _} = AzureBlob.head(key, ctx)
      :ok = AzureBlob.delete(key, ctx)

      for request <- recorded_requests(server_state) do
        assert request.headers["x-ms-version"] == "2021-12-02"
        assert request.query["sv"] == "2021-12-02"
      end
    end

    test "surfaces unexpected upload statuses as errors", %{endpoint_url: endpoint_url} do
      ctx = http_context(endpoint_url)
      key = "force-status-400/explode.txt"

      assert {:error, %AshStorage.Error.Invalid{operation: :upload, reason: 400}} =
               AzureBlob.upload(key, source("boom"), ctx)
    end

    test "maps Azure's statuses and codes to errors", %{endpoint_url: endpoint_url} do
      ctx = http_context(endpoint_url)
      md5 = Base.encode64(:crypto.hash(:md5, "data"))

      assert {:error,
              %AshStorage.Error.ChecksumMismatch{
                operation: :upload,
                algorithm: :md5,
                expected: ^md5
              }} = AzureBlob.upload("force-status-400-Md5Mismatch/a.txt", source("data"), ctx)

      assert {:error, %AshStorage.Error.Invalid{reason: "InvalidHeaderValue"}} =
               AzureBlob.upload("force-status-400-InvalidHeaderValue/a.txt", source("data"), ctx)

      assert {:error, %AshStorage.Error.Denied{reason: "AuthenticationFailed"}} =
               AzureBlob.upload(
                 "force-status-403-AuthenticationFailed/a.txt",
                 source("data"),
                 ctx
               )

      # 501, which Req does not retry
      assert {:error, %AshStorage.Error.Unavailable{reason: 501}} =
               AzureBlob.upload("force-status-501/a.txt", source("data"), ctx)

      # a DELETE, which Req does not retry
      assert {:error, %AshStorage.Error.Unavailable{reason: 429}} =
               AzureBlob.delete("force-status-429/a.txt", ctx)

      assert {:error, %AshStorage.Error.Unavailable{reason: 408}} =
               AzureBlob.delete("force-status-408/a.txt", ctx)
    end

    test "refuses a source whose checksum doesn't match its body, and sends nothing",
         %{endpoint_url: endpoint_url, server_state: server_state} do
      ctx = http_context(endpoint_url)

      assert {:error,
              %AshStorage.Error.ChecksumMismatch{
                operation: :upload,
                key: "k.txt",
                algorithm: :sha256
              }} = AzureBlob.upload("k.txt", AshStorage.Test.Helpers.mismatched_source("x"), ctx)

      assert recorded_requests(server_state) == []
    end

    test "sends the source's MD5 as Content-MD5 and x-ms-blob-content-md5 on PUT",
         %{endpoint_url: endpoint_url, server_state: server_state} do
      ctx = http_context(endpoint_url)
      {:ok, _} = AzureBlob.upload("with/md5.txt", source("any data"), ctx)

      md5 = Base.encode64(:crypto.hash(:md5, "any data"))
      [put_request] = recorded_requests(server_state)
      assert put_request.headers["content-md5"] == md5
      assert put_request.headers["x-ms-blob-content-md5"] == md5
    end

    test "sends the source's content type, and the option's only for a source without one",
         %{endpoint_url: endpoint_url, server_state: server_state} do
      with_option = http_context(endpoint_url, content_type: "text/csv")

      for {source, ctx} <- [
            {source("x", content_type: "image/png"), with_option},
            {source("x", content_type: "image/png"), http_context(endpoint_url)},
            {source("x"), with_option},
            {source("x", content_type: ""), with_option},
            {source("x"), http_context(endpoint_url)}
          ] do
        assert {:ok, _} = AzureBlob.upload("typed.bin", source, ctx)
      end

      assert Enum.map(recorded_requests(server_state), & &1.headers["content-type"]) ==
               ["image/png", "image/png", "text/csv", "text/csv", nil]
    end

    test "sends the service's :cache_control, and none without it",
         %{endpoint_url: endpoint_url, server_state: server_state} do
      value = "public, max-age=60"
      with_option = http_context(endpoint_url, cache_control: value)

      for ctx <- [with_option, http_context(endpoint_url)],
          do: assert({:ok, _} = AzureBlob.upload("cached.bin", source("x"), ctx))

      assert Enum.map(recorded_requests(server_state), & &1.headers["x-ms-blob-cache-control"]) ==
               [value, nil]
    end

    test "surfaces unexpected download statuses as errors", %{endpoint_url: endpoint_url} do
      ctx = http_context(endpoint_url)
      key = "force-status-400/explode.txt"

      assert {:error, %AshStorage.Error.Invalid{operation: :stream, reason: 400}} =
               read(AzureBlob, key, ctx)
    end

    test "surfaces unexpected delete statuses as errors", %{endpoint_url: endpoint_url} do
      ctx = http_context(endpoint_url)
      key = "force-status-400/explode.txt"

      assert {:error, %AshStorage.Error.Invalid{operation: :delete, reason: 400}} =
               AzureBlob.delete(key, ctx)
    end

    test "surfaces unexpected head statuses as errors", %{endpoint_url: endpoint_url} do
      ctx = http_context(endpoint_url)
      key = "force-status-400/explode.txt"

      assert {:error, %AshStorage.Error.Invalid{operation: :head, reason: 400}} =
               AzureBlob.head(key, ctx)
    end
  end

  describe "head/2" do
    alias AshStorage.Test.FixedHttpServer

    defp head_with(headers),
      do: AzureBlob.head("k", http_context(FixedHttpServer.start(200, headers)))

    test "reports the blob's size, type and MD5" do
      md5 = Base.encode64(:crypto.hash(:md5, "data"))

      assert head_with([
               {"content-length", "20971520"},
               {"content-type", "image/png"},
               {"content-md5", md5},
               {"etag", ~s("0x8D4BCC2E4835CD0")},
               {"x-ms-blob-type", "BlockBlob"}
             ]) ==
               {:ok, %{byte_size: 20_971_520, content_type: "image/png", checksum: {:md5, md5}}}
    end

    test "reports no type and no checksum of a blob that has none, and the size of an empty one" do
      # Azure's ETag is not the MD5 of the bytes
      etag = ~s("#{Base.encode16(:crypto.hash(:md5, ""), case: :lower)}")

      assert head_with([{"content-length", "0"}, {"etag", etag}]) ==
               {:ok, %{byte_size: 0, content_type: nil, checksum: nil}}
    end
  end

  describe "head/2 on what a target does not store" do
    test "a block blob is no mismatch" do
      assert {:ok, head} = head_with([{"x-ms-blob-type", "BlockBlob"}])
      refute Map.has_key?(head, :mismatch)
    end

    test "a page or an append blob is a mismatch of its type" do
      for type <- ["PageBlob", "AppendBlob"] do
        assert {:ok, %{mismatch: {:blob_type, "BlockBlob", ^type}}} =
                 head_with([{"x-ms-blob-type", type}])
      end
    end

    test "a blob that a copy created is a mismatch, without the copy's source" do
      source = "https://other.blob.core.windows.net/c/src?sig=secret"

      assert {:ok, %{mismatch: {:copy_id, nil, "copy-1"}} = head} =
               head_with([
                 {"x-ms-blob-type", "BlockBlob"},
                 {"x-ms-copy-id", "copy-1"},
                 {"x-ms-copy-status", "success"},
                 {"x-ms-copy-source", source}
               ])

      refute inspect(head) =~ "secret"
    end

    test "a copied page blob is reported by its type" do
      assert {:ok, %{mismatch: {:blob_type, "BlockBlob", "PageBlob"}}} =
               head_with([{"x-ms-blob-type", "PageBlob"}, {"x-ms-copy-id", "copy-1"}])
    end
  end

  describe "errors from Azure" do
    alias AshStorage.Test.FixedHttpServer

    test "the code in x-ms-error-code is read when the body has none" do
      endpoint_url =
        FixedHttpServer.start(403, [{"x-ms-error-code", "AuthorizationPermissionMismatch"}])

      assert {:error,
              %AshStorage.Error.Denied{
                operation: :delete,
                reason: "AuthorizationPermissionMismatch"
              }} = AzureBlob.delete("k", http_context(endpoint_url))

      assert {:error,
              %AshStorage.Error.Denied{
                operation: :stream,
                reason: "AuthorizationPermissionMismatch"
              }} = AzureBlob.stream("k", http_context(endpoint_url), [])
    end

    test "a read sends no range, and a range is Azure's x-ms-range header" do
      ctx = http_context(FixedHttpServer.start(200, [], "0123456789"))
      assert {:ok, stream} = AzureBlob.stream("k", ctx, [])
      assert "0123456789" == Enum.join(stream)
      assert_receive {:fixed_http_request, "GET " <> _ = whole}
      refute whole =~ ~r/\r\nx-ms-range:/i

      ctx = http_context(FixedHttpServer.start(206, [], "2345"))
      assert {:ok, stream} = AzureBlob.stream("k", ctx, range: {2, 5})
      assert "2345" == Enum.join(stream)
      assert_receive {:fixed_http_request, "GET " <> _ = part}
      assert part =~ ~r/\r\nx-ms-range: bytes=2-5(\r\n|$)/i

      ctx = http_context(FixedHttpServer.start(206, [], "789"))
      assert {:ok, _stream} = AzureBlob.stream("k", ctx, range: {7, nil})
      assert_receive {:fixed_http_request, "GET " <> _ = rest}
      assert rest =~ ~r/\r\nx-ms-range: bytes=7-(\r\n|$)/i
    end

    test "a full read pool fails reads within `:read_pool_timeout`, and not the other requests" do
      url =
        FixedHttpServer.start_script([
          {200, [{"content-length", "100000"}], ["abc", :stall]},
          # head/2, upload/3 and delete/2, in that order
          {200, [], ""},
          {201, [], ""},
          {202, [], ""}
        ])

      # The wait is an option of the request, not of the pool: the read that
      # holds the pool waits long, the reads that must fail briefly, on one pool.
      held_ctx = http_context(url, read_pool_size: 1, read_pool_timeout: 30_000)
      assert {:ok, held} = AzureBlob.stream("k", held_ctx, [])
      ctx = http_context(url, read_pool_size: 1, read_pool_timeout: 50)

      assert {:ok, _} = AzureBlob.head("k", ctx)
      assert {:ok, %{}} = AzureBlob.upload("other", source("data"), ctx)
      assert :ok = AzureBlob.delete("other", ctx)

      full = %AshStorage.Error.Unavailable{operation: :stream, key: "k", reason: :pool_timeout}
      started = System.monotonic_time(:millisecond)
      assert {:error, ^full} = AzureBlob.stream("k", ctx, [])
      waited = System.monotonic_time(:millisecond) - started
      # 50 ms asked, where the default is 5 seconds
      assert waited < 2_000
      # a whole read goes through the read pool too
      assert {:error, ^full} = read(AzureBlob, "k", ctx)

      assert {:halted, nil} = Enumerable.reduce(held, {:halt, nil}, fn _, acc -> {:halt, acc} end)
    end

    test "a read pool option that is not a positive integer is Invalid, and nothing is sent" do
      for {option, reason} <- [
            read_pool_size: :invalid_read_pool_size,
            read_pool_timeout: :invalid_read_pool_timeout
          ],
          value <- [0, "5"] do
        ctx = http_context(FixedHttpServer.start(200, [], "data"), [{option, value}])

        assert {:error, %AshStorage.Error.Invalid{operation: :stream, key: "k", reason: ^reason}} =
                 AzureBlob.stream("k", ctx, [])

        refute_received {:fixed_http_request, _}
      end
    end

    test "a range past the end is empty, and a range answered with the whole blob is Unavailable" do
      ctx = http_context(FixedHttpServer.start(416, [{"x-ms-error-code", "InvalidRange"}]))
      assert {:ok, []} = AzureBlob.stream("k", ctx, range: {12, 14})

      ctx = http_context(FixedHttpServer.start(200, [], "0123456789"))

      assert {:error, %AshStorage.Error.Unavailable{operation: :stream, reason: :range_ignored}} =
               AzureBlob.stream("k", ctx, range: {2, 5})
    end

    test "a request that gets no response is Unavailable, with the transport's reason" do
      # a port that nothing listens on
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      :ok = :gen_tcp.close(socket)

      # a DELETE, which Req does not retry
      assert {:error, %AshStorage.Error.Unavailable{operation: :delete, reason: :econnrefused}} =
               AzureBlob.delete("k", http_context("http://127.0.0.1:#{port}"))
    end
  end

  describe "options that are refused" do
    test "`:cache_control` that is not a header value, by validate!/1" do
      module = Module.concat(__MODULE__, "BootCacheControl")
      compile_services(module, "service :configured")
      validate = &validate_services(module, configured: {AzureBlob, [cache_control: &1]})

      for value <- ["", "public\r\nx: y", :public, nil] do
        assert validate.(value) =~
                 ":configured is defined with `:cache_control` that is not a header value"
      end

      assert validate.("public, max-age=31536000, immutable") == :ok
    end

    test "`:public_base_url` that is not a URL, by validate!/1" do
      module = Module.concat(__MODULE__, "BootPublicBaseUrl")
      compile_services(module, "service :configured")
      validate = &validate_services(module, configured: {AzureBlob, [public_base_url: &1]})

      for value <- [
            "cdn.example.com",
            "/files",
            "ftp://cdn.example.com",
            "https://",
            "https://cdn.example.com/?a=b",
            "https://cdn.example.com/#a",
            "https://cdn example.com",
            :cdn
          ] do
        assert validate.(value) =~
                 ":configured is defined with `:public_base_url` that is not an http or https URL"
      end

      for value <- ["https://cdn.example.com", "http://localhost:4000/files/", "", nil],
          do: assert(validate.(value) == :ok)
    end

    for {option, value, message} <- [
          {:read_pool_size, -1,
           ":m is defined with `:read_pool_size` that is not a positive integer"}
        ] do
      test "`#{inspect(option)}` #{inspect(value)}, in the services section" do
        module = Module.concat(__MODULE__, "Section#{unquote(Macro.camelize("#{option}"))}")
        opts = [{unquote(option), unquote(value)}, account: "a"]

        {message, output} =
          compile_services(module, "service :m, {AshStorage.Service.AzureBlob, #{inspect(opts)}}")

        assert message =~ unquote(message)
        assert output =~ unquote(message)
      end
    end

    for option <- [:read_pool_size, :read_pool_timeout] do
      test "`#{inspect(option)}` that is not a positive integer, by validate!/1" do
        module = Module.concat(__MODULE__, "Boot#{unquote(Macro.camelize("#{option}"))}")
        compile_services(module, "service :configured")
        validate = &validate_services(module, configured: {AzureBlob, [{unquote(option), &1}]})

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
          direct_upload_expires_in: 60
        ] do
      test "`#{inspect(option)}`, which the service no longer reads, by validate!/1" do
        module = Module.concat(__MODULE__, "Boot#{unquote(Macro.camelize("#{option}"))}")
        compile_services(module, "service :configured")
        opts = [{:bucket, "b"}, {unquote(option), unquote(value)}]

        assert validate_services(module, configured: {AzureBlob, opts}) =~
                 ":configured is defined with `#{inspect(unquote(option))}`, " <>
                   "which AshStorage.Service.AzureBlob no longer reads"
      end
    end
  end

  defp http_context(endpoint_url, extra_opts \\ []) do
    Context.new(
      Keyword.merge(
        [
          account: "devstoreaccount1",
          container: @container,
          account_key: @account_key,
          endpoint_url: endpoint_url
        ],
        extra_opts
      )
    )
  end

  defp start_mock_azure do
    {:ok, server_state} = Agent.start(fn -> %{objects: %{}, md5s: %{}, requests: []} end)

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listener)
    acceptor = spawn(fn -> accept_loop(listener, server_state) end)

    on_exit(fn ->
      :gen_tcp.close(listener)
      Process.exit(acceptor, :shutdown)
      Agent.stop(server_state)
    end)

    {:ok, endpoint_url: "http://127.0.0.1:#{port}/devstoreaccount1", server_state: server_state}
  end

  defp accept_loop(listener, server_state) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        spawn(fn -> serve_connection(socket, server_state) end)
        accept_loop(listener, server_state)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve_connection(socket, server_state) do
    case read_request(socket) do
      {:ok, request} ->
        case handle_mock_request(request, server_state) do
          {status, body} -> send_response(socket, status, body)
          {status, body, headers} -> send_response(socket, status, body, headers)
        end

      {:error, _reason} ->
        send_response(socket, 400, "")
    end
  after
    :gen_tcp.close(socket)
  end

  defp read_request(socket) do
    with {:ok, raw_request} <- recv_until_headers(socket, <<>>),
         [raw_headers, buffered_body] <- :binary.split(raw_request, "\r\n\r\n"),
         [request_line | header_lines] <- String.split(raw_headers, "\r\n"),
         [method, target, _version] <- String.split(request_line, " ", parts: 3) do
      headers = parse_headers(header_lines)
      content_length = headers |> Map.get("content-length", "0") |> String.to_integer()

      with {:ok, body} <- read_body(socket, buffered_body, content_length) do
        uri = URI.parse(target)

        {:ok,
         %{
           method: method,
           path: uri.path,
           query: URI.decode_query(uri.query || ""),
           headers: headers,
           body: body
         }}
      end
    else
      _ -> {:error, :bad_request}
    end
  end

  defp recv_until_headers(socket, buffer) do
    case :binary.match(buffer, "\r\n\r\n") do
      {_start, _length} ->
        {:ok, buffer}

      :nomatch ->
        case :gen_tcp.recv(socket, 0, 5_000) do
          {:ok, chunk} -> recv_until_headers(socket, buffer <> chunk)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp read_body(_socket, buffered_body, 0), do: {:ok, binary_part(buffered_body, 0, 0)}

  defp read_body(socket, buffered_body, content_length)
       when byte_size(buffered_body) < content_length do
    case :gen_tcp.recv(socket, content_length - byte_size(buffered_body), 5_000) do
      {:ok, chunk} -> read_body(socket, buffered_body <> chunk, content_length)
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_body(_socket, buffered_body, content_length) do
    {:ok, binary_part(buffered_body, 0, content_length)}
  end

  defp parse_headers(header_lines) do
    Map.new(header_lines, fn line ->
      [name, value] = String.split(line, ":", parts: 2)
      {String.downcase(name), String.trim_leading(value)}
    end)
  end

  defp handle_mock_request(request, server_state) do
    case blob_key_from_path(request.path) do
      {:ok, key} ->
        request = Map.put(request, :key, key)
        record_request(server_state, request)

        case forced_status(key) do
          {:ok, status, nil} ->
            {status, ""}

          {:ok, status, code} ->
            {status, "<?xml version=\"1.0\"?><Error><Code>#{code}</Code></Error>"}

          :none ->
            handle_blob_request(request, server_state)
        end

      :error ->
        {404, ""}
    end
  end

  defp forced_status(key) do
    case Regex.run(~r/^force-status-(\d{3})(?:-(\w+))?\//, key) do
      [_, status] -> {:ok, String.to_integer(status), nil}
      [_, status, code] -> {:ok, String.to_integer(status), code}
      _ -> :none
    end
  end

  # As Azure: write permission puts any blob, create permission only a
  # blob that does not exist yet
  defp handle_blob_request(%{method: "PUT"} = request, server_state) do
    exists? = Agent.get(server_state, &Map.has_key?(&1.objects, request.key))

    cond do
      !(has_permission?(request, "w") or (has_permission?(request, "c") and not exists?)) ->
        {403, ""}

      request.headers["x-ms-blob-type"] != "BlockBlob" ->
        {400, ""}

      true ->
        Agent.update(server_state, fn state ->
          %{
            state
            | objects: Map.put(state.objects, request.key, request.body),
              md5s: Map.put(state.md5s, request.key, request.headers["x-ms-blob-content-md5"])
          }
        end)

        {201, ""}
    end
  end

  defp handle_blob_request(%{method: "GET"} = request, server_state) do
    if has_permission?(request, "r") do
      case stored_object(server_state, request.key) do
        {:ok, body} -> {200, body}
        :error -> {404, ""}
      end
    else
      {403, ""}
    end
  end

  defp handle_blob_request(%{method: "HEAD"} = request, server_state) do
    if has_permission?(request, "r") do
      case stored_object(server_state, request.key) do
        {:ok, _body} ->
          case Agent.get(server_state, &Map.get(&1.md5s, request.key)) do
            nil -> {200, ""}
            md5 -> {200, "", [{"content-md5", md5}]}
          end

        :error ->
          {404, ""}
      end
    else
      {403, ""}
    end
  end

  defp handle_blob_request(%{method: "DELETE"} = request, server_state) do
    if has_permission?(request, "d") do
      existed? =
        Agent.get_and_update(server_state, fn state ->
          {Map.has_key?(state.objects, request.key),
           %{state | objects: Map.delete(state.objects, request.key)}}
        end)

      if existed?, do: {202, ""}, else: {404, ""}
    else
      {403, ""}
    end
  end

  defp handle_blob_request(_request, _server_state), do: {405, ""}

  defp blob_key_from_path(path) do
    case String.split(path || "", "/", trim: true) do
      [_account, _container | key_segments] when key_segments != [] ->
        {:ok, Enum.map_join(key_segments, "/", &URI.decode/1)}

      _ ->
        :error
    end
  end

  defp has_permission?(request, permission) do
    request.query |> Map.get("sp", "") |> String.contains?(permission)
  end

  defp stored_object(server_state, key) do
    Agent.get(server_state, fn state -> Map.fetch(state.objects, key) end)
  end

  defp record_request(server_state, request) do
    Agent.update(server_state, fn state -> %{state | requests: [request | state.requests]} end)
  end

  defp recorded_requests(server_state) do
    Agent.get(server_state, fn state -> Enum.reverse(state.requests) end)
  end

  defp send_response(socket, status, body, headers \\ []) do
    response = [
      "HTTP/1.1 ",
      Integer.to_string(status),
      " ",
      reason_phrase(status),
      "\r\n",
      Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end),
      "content-length: ",
      Integer.to_string(byte_size(body)),
      "\r\nconnection: close\r\n\r\n",
      body
    ]

    :gen_tcp.send(socket, response)
  end

  defp reason_phrase(200), do: "OK"
  defp reason_phrase(201), do: "Created"
  defp reason_phrase(202), do: "Accepted"
  defp reason_phrase(400), do: "Bad Request"
  defp reason_phrase(403), do: "Forbidden"
  defp reason_phrase(404), do: "Not Found"
  defp reason_phrase(405), do: "Method Not Allowed"
  defp reason_phrase(_status), do: "Status"

  defp expected_signature(
         permissions,
         expiry,
         canonicalized_resource,
         protocol,
         response_headers \\ %{}
       ) do
    string_to_sign =
      [
        permissions,
        "",
        expiry,
        canonicalized_resource,
        "",
        "",
        protocol,
        "2020-12-06",
        "b",
        "",
        "",
        Map.get(response_headers, "rscc", ""),
        Map.get(response_headers, "rscd", ""),
        Map.get(response_headers, "rsce", ""),
        Map.get(response_headers, "rscl", ""),
        Map.get(response_headers, "rsct", "")
      ]
      |> Enum.join("\n")

    :crypto.mac(:hmac, :sha256, "test account key", string_to_sign)
    |> Base.encode64()
  end
end
