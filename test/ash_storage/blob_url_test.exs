defmodule AshStorage.BlobUrlTest do
  # `Operations.blob_url/2`: the service's URL of a blob, or one that
  # `AshStorage.Plug.Blobs` serves
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [signing_secret: 0]

  alias AshStorage.Operations
  alias AshStorage.Pipeline.Rows
  alias AshStorage.Token

  defmodule UrlOnlyService do
    @moduledoc false
    # Grants `:url` and not `:url_disposition`
    use AshStorage.Test.StubService

    @impl true
    def capabilities(_ctx), do: [:url]

    @impl true
    def url(key, _ctx, _options), do: {:ok, "https://service.test/" <> key}
  end

  @disk_secret "blob-url-test-disk-secret-0123456789abcdef"

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      attachment: false,
      base_url: "/storage/blobs",
      services: [
        no_url: {AshStorage.Test.NoUrlService, []},
        url_only: {AshStorage.BlobUrlTest.UrlOnlyService, []},
        capturing: {AshStorage.Test.ContextCapturingService, []},
        disk:
          {AshStorage.Service.Disk,
           root: "priv/blob_url_test",
           base_url: "/files",
           url_secret: "blob-url-test-disk-secret-0123456789abcdef"},
        plain_disk:
          {AshStorage.Service.Disk, root: "priv/blob_url_test_plain", base_url: "/plain"},
        sas_token:
          {AshStorage.Service.AzureBlob,
           account: "account", container: "files", sas_token: "sp=r&sig=x", presigned: true}
      ]
  end

  defmodule NoBaseUrl do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      attachment: false,
      services: [no_url: {AshStorage.Test.NoUrlService, []}]
  end

  defmodule NoSecret do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      attachment: false,
      base_url: "/storage/blobs",
      signing_secret: nil,
      services: [no_url: {AshStorage.Test.NoUrlService, []}]
  end

  defmodule TenMinutes do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      attachment: false,
      base_url: "/storage/blobs",
      app_url_lifetime: {10, :minute}
  end

  defmodule TenantStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      attachment: false,
      base_url: "/storage/blobs",
      multitenancy: :context
  end

  defp blob!(resource \\ Storage.Blob, attrs \\ %{}, opts \\ []) do
    attrs =
      Map.merge(
        %{
          key: "k/#{System.unique_integer([:positive])}",
          filename: "report.pdf",
          content_type: "application/pdf",
          byte_size: 4,
          service_name: "test"
        },
        attrs
      )

    {:ok, blob} = Rows.create_blob(resource, attrs, :stored, opts)
    blob
  end

  # The path and the verified claims of an application URL
  defp app_url!(blob, opts) do
    assert {:ok, url} = Operations.blob_url(blob, opts)
    assert ["", "storage", "blobs", token | name] = String.split(url, "/")
    assert {:ok, claims} = Token.verify(token, signing_secret(), purpose: :serve_blob)
    {name, claims}
  end

  describe "`:serve_through`" do
    test ":app gives an application URL with a token for the blob" do
      blob = blob!()
      {name, claims} = app_url!(blob, serve_through: :app)

      assert name == ["report.pdf"]
      assert claims["b"] == to_string(blob.id)
      assert claims["m"] == inspect(Storage.Blob)
      assert claims["e"] - claims["i"] == 3600
      refute Map.has_key?(claims, "n")
      refute Map.has_key?(claims, "d")
    end

    test ":service gives the service's URL" do
      blob = blob!()

      assert Operations.blob_url(blob, serve_through: :service) ==
               {:ok, "http://test.local/storage/#{blob.key}"}

      assert {:error, %AshStorage.Error.Unsupported{capability: :url}} =
               Operations.blob_url(blob!(Storage.Blob, %{service_name: "no_url"}),
                 serve_through: :service
               )
    end

    test "of a blob on Disk carries the row's filename and content type" do
      blob =
        blob!(Storage.Blob, %{service_name: "disk", filename: "a.txt", content_type: "text/csv"})

      assert {:ok, "/files/" <> rest} = Operations.blob_url(blob, serve_through: :service)
      assert [_key, "token=" <> token] = String.split(rest, "?")
      assert {:ok, claims} = Token.verify(token, @disk_secret, purpose: :download)
      assert claims["s"] == blob.key
      assert claims["f"] == "a.txt"
      assert claims["t"] == "text/csv"
    end

    test "gives the service the row's filename and content type in its URL options" do
      blob =
        blob!(Storage.Blob, %{
          service_name: "capturing",
          filename: "a.txt",
          content_type: "text/csv"
        })

      assert {:ok, _url} = Operations.blob_url(blob, serve_through: :service)

      options = AshStorage.Test.ContextCapturingService.captured_url_options(blob.key)
      assert {options.filename, options.content_type} == {"a.txt", "text/csv"}
    end

    test "without it is the service's URL when the service grants :url, else the application's" do
      blob = blob!()
      assert Operations.blob_url(blob) == {:ok, "http://test.local/storage/#{blob.key}"}

      no_url = blob!(Storage.Blob, %{service_name: "no_url"})
      assert {:ok, "/storage/blobs/v1." <> _} = Operations.blob_url(no_url)
    end

    test "without it, a service that cannot be resolved is an error" do
      blob = blob!(Storage.Blob, %{service_name: "removed"})

      assert {:error, %AshStorage.Error.UnknownService{}} = Operations.blob_url(blob)
      assert {:ok, "/storage/blobs/" <> _} = Operations.blob_url(blob, serve_through: :app)
    end
  end

  describe "`:disposition`" do
    test "goes into an application URL's token" do
      blob = blob!()

      for disposition <- [:inline, :attachment] do
        {_name, claims} = app_url!(blob, serve_through: :app, disposition: disposition)
        assert claims["d"] == Atom.to_string(disposition)
      end
    end

    test "goes to the service, and needs its :url_disposition" do
      blob = blob!()

      assert {:ok, url} =
               Operations.blob_url(blob, serve_through: :service, disposition: :attachment)

      assert url =~ "disposition=attachment"

      url_only = blob!(Storage.Blob, %{service_name: "url_only"})
      assert {:ok, "https://service.test/" <> _} = Operations.blob_url(url_only)

      for disposition <- [:inline, :attachment] do
        assert {:error,
                %AshStorage.Error.Unsupported{operation: :url, capability: :url_disposition}} =
                 Operations.blob_url(url_only, disposition: disposition)
      end
    end
  end

  describe "the lifetime" do
    test "of an application URL is `:expires_in`" do
      {_name, claims} = app_url!(blob!(), serve_through: :app, expires_in: 60)
      assert claims["e"] - claims["i"] == 60
    end

    test "of a signed service URL is `:expires_in` when that is shorter, and never longer" do
      blob = blob!(Storage.Blob, %{service_name: "disk"})

      # the Disk service's default is an hour
      for {opts, lifetime} <- [
            {[expires_in: 60], 60},
            {[expires_in: 60, serve_through: :service], 60},
            {[expires_in: 7200], 3600},
            {[], 3600}
          ] do
        assert {:ok, "/files/" <> rest} = Operations.blob_url(blob, opts)
        assert [_key, "token=" <> token] = String.split(rest, "?")
        assert {:ok, claims} = Token.verify(token, @disk_secret, purpose: :download)
        assert claims["e"] - claims["i"] == lifetime
      end
    end

    test "does not change a service URL that never expires" do
      blob = blob!(Storage.Blob, %{service_name: "plain_disk"})
      assert {:ok, "/plain/" <> _ = url} = Operations.blob_url(blob)
      assert Operations.blob_url(blob, expires_in: 60) == {:ok, url}
    end

    test "is Unsupported for a service URL that cannot be limited" do
      blob = blob!(Storage.Blob, %{service_name: "sas_token"})
      assert {:ok, "https://" <> _} = Operations.blob_url(blob)

      assert {:error, %AshStorage.Error.Unsupported{reason: :expires_in_with_sas_token}} =
               Operations.blob_url(blob, expires_in: 60)
    end

    test "of an application URL without `:expires_in` is the `app_url_lifetime`" do
      {_name, claims} = app_url!(blob!(TenMinutes.Blob), serve_through: :app)
      assert claims["e"] - claims["i"] == 600
    end

    test "of an application URL with `:expires_in` is that, longer or shorter" do
      blob = blob!(TenMinutes.Blob)

      for seconds <- [60, 7200] do
        {_name, claims} = app_url!(blob, serve_through: :app, expires_in: seconds)
        assert claims["e"] - claims["i"] == seconds
      end
    end

    test "of a service URL does not depend on the `app_url_lifetime`" do
      key = "same/#{System.unique_integer([:positive])}"

      for resource <- [Storage.Blob, TenMinutes.Blob] do
        assert Operations.blob_url(blob!(resource, %{key: key})) ==
                 {:ok, "http://test.local/storage/#{key}"}
      end
    end

    test "`app_url_lifetime` of the wrong form does not compile" do
      for {lifetime, index} <- Enum.with_index([{0, :minute}, 600, {10, :minutes}]) do
        assert_raise Spark.Error.DslError, ~r/app_url_lifetime/, fn ->
          Module.create(
            Module.concat(__MODULE__, "BadLifetime#{index}"),
            quote do
              use AshStorage.Test.StorageResources,
                attachment: false,
                app_url_lifetime: unquote(Macro.escape(lifetime))
            end,
            Macro.Env.location(__ENV__)
          )
        end
      end
    end
  end

  describe "the name" do
    test "is the filename, percent-encoded" do
      {name, _claims} =
        app_url!(blob!(Storage.Blob, %{filename: "a b/ü?.pdf"}), serve_through: :app)

      assert name == ["a%20b%2F%C3%BC%3F.pdf"]
    end

    test "is `_` for a filename of `.` or `..`" do
      for filename <- [".", ".."] do
        {name, _claims} =
          app_url!(blob!(Storage.Blob, %{filename: filename}), serve_through: :app)

        assert name == ["_"]
      end
    end
  end

  describe "the tenant" do
    test "is the call's, else the row's" do
      blob = blob!(TenantStorage.Blob, %{}, tenant: "org_a")

      {_name, claims} = app_url!(blob, serve_through: :app, tenant: "org_b")
      assert claims["n"] == "org_b"

      {_name, claims} = app_url!(blob, serve_through: :app)
      assert claims["n"] == "org_a"
    end
  end

  describe "an application URL" do
    test "without a base_url is Invalid" do
      blob = blob!(NoBaseUrl.Blob, %{service_name: "no_url"})

      for opts <- [[], [serve_through: :app]] do
        assert {:error,
                %AshStorage.Error.Invalid{operation: :blob_url, reason: :missing_base_url}} =
                 Operations.blob_url(blob, opts)
      end
    end

    test "without a signing_secret is Invalid" do
      blob = blob!(NoSecret.Blob, %{service_name: "no_url"})

      assert {:error,
              %AshStorage.Error.Invalid{operation: :blob_url, reason: :missing_signing_secret}} =
               Operations.blob_url(blob)
    end

    test "takes the base_url of the configuration over the section's" do
      blob = blob!(AshStorage.Test.Blob)
      config = Application.get_env(:ash_storage, AshStorage.Test.Blob)
      on_exit(fn -> restore(config) end)

      assert {:error, %AshStorage.Error.Invalid{reason: :missing_base_url}} =
               Operations.blob_url(blob, serve_through: :app)

      put_base_url(config, "https://files.example.test/blobs")

      assert {:ok, "https://files.example.test/blobs/v1." <> _} =
               Operations.blob_url(blob, serve_through: :app)

      put_base_url(config, "/blobs/")

      assert {:error, %AshStorage.Error.Invalid{reason: :invalid_base_url}} =
               Operations.blob_url(blob, serve_through: :app)
    end
  end

  defp put_base_url(config, url) do
    Application.put_env(
      :ash_storage,
      AshStorage.Test.Blob,
      Keyword.put(config || [], :base_url, url)
    )
  end

  defp restore(nil), do: Application.delete_env(:ash_storage, AshStorage.Test.Blob)
  defp restore(config), do: Application.put_env(:ash_storage, AshStorage.Test.Blob, config)

  describe "base_url in the blob section" do
    test "is a path or an absolute URL without a trailing slash" do
      for url <- ["/blobs", "/storage/blobs", "https://files.example.com/blobs", "http://h"] do
        assert AshStorage.BlobResource.validate_base_url(url) == {:ok, url}
      end

      for url <- [
            "",
            "/",
            "/blobs/",
            "blobs",
            "//host/blobs",
            "ftp://host/blobs",
            "https:///blobs",
            "/blobs?x=1",
            "/blobs#f",
            "/my blobs",
            "/blobs\t",
            "/blobs\n",
            "/blobs\u00A0x",
            "/bl\\obs",
            "https://host\\@evil.test/blobs",
            <<"/blobs", 0xFF>>,
            :blobs
          ] do
        assert {:error, _} = AshStorage.BlobResource.validate_base_url(url)
      end
    end

    test "of the wrong form does not compile" do
      assert_raise Spark.Error.DslError, ~r/base_url/, fn ->
        defmodule BadBaseUrl do
          @moduledoc false
          use AshStorage.Test.StorageResources, attachment: false, base_url: "/blobs/"
        end
      end
    end
  end

  test "raises on an option of the wrong form" do
    blob = blob!()

    for opts <- [
          [serve_through: :cdn],
          [disposition: "attachment"],
          [expires_in: 0],
          [expires_in: "60"]
        ] do
      assert_raise ArgumentError, fn -> Operations.blob_url(blob, opts) end
    end
  end
end
