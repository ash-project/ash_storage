defmodule AshStorage.Plug.RedirectTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.PlugHelpers, only: [header: 2]

  import Plug.Test

  alias AshStorage.Plug.Redirect

  import AshStorage.Test.SignedUrls

  alias AshStorage.Service.UrlOptions

  defmodule CapturingService do
    @moduledoc false
    # Reports the URL options `url/3` receives to the test process. Grants
    # :serve_by_key, :url and :url_disposition unless `grants:` says otherwise.
    use AshStorage.Test.StubService

    @impl true
    def capabilities(ctx),
      do: Keyword.get(ctx.service_opts, :grants, [:serve_by_key, :url, :url_disposition])

    @impl true
    def url(key, ctx, options) do
      parent = Keyword.fetch!(ctx.service_opts, :test_pid)
      send(parent, {:url_called, key, options})

      case Keyword.get(ctx.service_opts, :answer) do
        nil -> {:ok, "https://example.test/#{key}"}
        error -> {:error, error}
      end
    end
  end

  @azure {AshStorage.Service.AzureBlob,
          account: "acct",
          account_key: Base.encode64("test account key"),
          container: "c",
          presigned: true}

  defp call(path, opts \\ []) do
    plug_opts =
      Redirect.init(
        Keyword.merge(
          [service: {AshStorage.Service.Test, base_url: "https://cdn.example/storage"}],
          opts
        )
      )

    conn(:get, path)
    |> Redirect.call(plug_opts)
  end

  # Returns the URL options `url/3` received.
  defp captured_opts(path, opts \\ []) do
    call(path, Keyword.put_new(opts, :service, {CapturingService, test_pid: self()}))
    assert_received {:url_called, _key, %UrlOptions{} = options}
    options
  end

  # Returns the response-header parameters of the Azure SAS URL.
  defp azure_params(path, opts \\ []) do
    [location] = path |> call([service: @azure] ++ opts) |> Plug.Conn.get_resp_header("location")

    location
    |> URI.parse()
    |> Map.fetch!(:query)
    |> URI.decode_query()
    |> Map.take(["rscd", "rsct"])
  end

  describe "redirecting" do
    test "issues 302 with location pointing at service.url/3" do
      conn = call("/photos/cat.jpg")

      assert conn.status == 302

      assert ["https://cdn.example/storage/photos/cat.jpg?disposition=attachment"] =
               Plug.Conn.get_resp_header(conn, "location")

      assert conn.resp_body == ""
    end

    test "uses configurable :status (e.g. 307)" do
      conn = call("/photos/cat.jpg", status: 307)

      assert conn.status == 307
    end

    test "forwards disposition/filename query params into the URL options" do
      plug_opts =
        Redirect.init(service: {CapturingService, test_pid: self()})

      conn(:get, "/doc.pdf?disposition=attachment&filename=annual-report.pdf")
      |> Redirect.call(plug_opts)

      assert_received {:url_called, "doc.pdf",
                       %UrlOptions{disposition: :attachment, filename: "annual-report.pdf"}}
    end

    test "redirects for a key the service does not have: there is no existence check" do
      conn = call("/never/stored.txt")

      assert conn.status == 302

      assert header(conn, "location") ==
               "https://cdn.example/storage/never/stored.txt?disposition=attachment"
    end

    test "answers 404 when the service says the key is not found" do
      error = %AshStorage.Error.NotFound{operation: :url, key: "gone.txt"}
      conn = call("/gone.txt", service: {CapturingService, test_pid: self(), answer: error})

      assert conn.status == 404
      assert header(conn, "location") == nil
    end

    test "answers 502 and logs when the service cannot give a URL" do
      service =
        {AshStorage.Service.S3,
         bucket: "b",
         region: "us-east-1",
         presigned: true,
         access_key_id_env: "ASH_STORAGE_NO_SUCH_ENV",
         secret_access_key_env: "ASH_STORAGE_NO_SUCH_ENV"}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          conn = call("/doc.pdf", service: service)
          send(self(), {:conn, conn})
        end)

      assert_received {:conn, conn}
      assert conn.status == 502
      assert header(conn, "location") == nil
      assert log =~ "missing_credentials"
    end

    test "raises for a service that does not grant :url or :serve_by_key" do
      for {grants, missing} <- [
            {[:serve_by_key], ":url"},
            {[:url, :url_disposition], ":serve_by_key"},
            {[], ":serve_by_key or :url"}
          ] do
        service = {CapturingService, test_pid: self(), grants: grants}

        assert_raise ArgumentError, ~r/CapturingService does not grant #{missing}, so/, fn ->
          call("/photo.png", service: service, inline: :images)
        end
      end

      refute_received {:url_called, _, _}
    end

    test "refuses a forced download with 403 and a warning when the service cannot carry it" do
      service = {CapturingService, test_pid: self(), grants: [:serve_by_key, :url]}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert call("/doc.pdf", service: service).status == 403
        end)

      assert log =~ "does not grant :url_disposition"
      refute_received {:url_called, _, _}

      # an inline decision does not need it
      assert call("/photo.png", service: service, inline: :images).status == 302
      assert_received {:url_called, "photo.png", %UrlOptions{disposition: :inline}}
    end

    test "unsigned Disk cannot force a download, so the redirect is refused" do
      service = {AshStorage.Service.Disk, root: "/nowhere", base_url: "/files"}

      ExUnit.CaptureLog.capture_log(fn ->
        assert call("/doc.pdf", service: service).status == 403
      end)

      assert header(call("/photo.png", service: service, inline: :images), "location") ==
               "/files/photo.png"
    end
  end

  describe "signed URLs" do
    @secret "redirect-secret-key-32bytes!!!!!!"

    test "redirects when the token is valid" do
      conn = call(signed_path("secret.txt", @secret), secret: @secret)

      assert conn.status == 302

      assert ["https://cdn.example/storage/secret.txt?disposition=attachment"] =
               Plug.Conn.get_resp_header(conn, "location")
    end

    # The cases a token can fail on are tested once, for SignedRequest.verify/3
    test "rejects a token the signed request check refuses, without asking for a URL" do
      path = rejected_paths("secret.txt", @secret)["a token for another key"]
      conn = call(path, service: {CapturingService, test_pid: self()}, secret: @secret)

      assert conn.status == 403
      assert conn.resp_body == "Forbidden"
      assert header(conn, "x-content-type-options") == "nosniff"
      assert header(conn, "location") == nil
      refute_received {:url_called, _, _}
    end

    test "passes :max_lifetime_seconds to the check" do
      path = signed_path("secret.txt", @secret, expires_in: 3600)
      assert call(path, secret: @secret, max_lifetime_seconds: 600).status == 403
    end

    test "parameters added to a signed URL do not reach Azure (#68)" do
      path = signed_path("doc.pdf", @secret) <> "&disposition=attachment&filename=evil.exe"

      assert azure_params(path, secret: @secret) == %{"rscd" => "attachment"}
    end

    test "on an unsigned mount the filename parameter does not choose the content type" do
      opts = captured_opts("/abc123?filename=evil.html", inline: ["text/html"])

      refute opts.content_type == "text/html"
      assert opts.disposition == :attachment
    end

    test "an unsigned filename parameter does not choose the content type" do
      path = signed_path("abc123", @secret) <> "&filename=evil.html"
      opts = captured_opts(path, secret: @secret, inline: ["text/html"])

      refute opts.content_type == "text/html"
      refute opts.filename == "evil.html"
      assert opts.disposition == :attachment
    end

    test "the claims reach the service" do
      path = signed_path("abc123", @secret, disposition: "attachment", filename: ~s(a"/b.png))
      opts = captured_opts(path, secret: @secret)
      assert %UrlOptions{disposition: :attachment, filename: "ab.png"} = opts

      path = signed_path("abc123", @secret, content_type: "image/png")
      opts = captured_opts(path, secret: @secret, inline: :images)
      assert %UrlOptions{disposition: :inline, content_type: "image/png"} = opts
    end
  end

  describe "inline policy" do
    test "asks for an attachment by default" do
      assert %UrlOptions{disposition: :attachment, content_type: nil} =
               captured_opts("/photo.png")
    end

    test "passes the content type and an inline disposition for an allowed type" do
      assert %UrlOptions{disposition: :inline, content_type: "image/png"} =
               captured_opts("/photo.png", inline: :images)

      assert %UrlOptions{disposition: :attachment, content_type: nil} =
               captured_opts("/photo.png?disposition=attachment", inline: :images)
    end

    test "the decision reaches the service whatever disposition it is configured with" do
      service = {CapturingService, test_pid: self(), disposition: "inline"}
      opts = captured_opts("/page.html", service: service, inline: :images)
      assert opts.disposition == :attachment
    end

    test "cleans the filename" do
      assert captured_opts("/doc.pdf?filename=a%22b").filename == "ab"
    end

    test "reaches presigned Azure URLs" do
      assert azure_params("/doc.pdf") == %{"rscd" => "attachment"}

      assert azure_params("/doc.pdf?disposition=inline%3B%20x&filename=a%22b") ==
               %{"rscd" => ~s(attachment; filename="ab")}

      assert azure_params("/photo.png", inline: :images) ==
               %{"rscd" => "inline", "rsct" => "image/png"}

      assert azure_params("/doc.pdf?disposition=attachment&filename=evil.exe") ==
               %{"rscd" => ~s(attachment; filename="evil.exe")}
    end
  end

  describe "methods and headers" do
    @secret "redirect-secret-key-32bytes!!!!!!"

    test "only GET and HEAD are answered" do
      plug_opts = Redirect.init(service: {CapturingService, test_pid: self()})

      conn = conn(:post, "/doc.pdf") |> Redirect.call(plug_opts)
      assert conn.status == 405
      assert header(conn, "allow") == "GET, HEAD"
      refute_received {:url_called, _, _}

      assert (conn(:head, "/doc.pdf") |> Redirect.call(plug_opts)).status == 302
    end

    test "every response carries nosniff and the cache-control stays" do
      plug_opts = Redirect.init(service: {AshStorage.Service.Test, base_url: "https://x"})

      for {conn, status} <- [
            {call("/doc.pdf"), 302},
            {call("/doc.pdf", secret: @secret), 403},
            {call("/"), 404},
            {conn(:put, "/doc.pdf") |> Redirect.call(plug_opts), 405}
          ] do
        assert conn.status == status
        assert header(conn, "x-content-type-options") == "nosniff"
      end

      assert header(call("/doc.pdf"), "cache-control") == "no-store, private"
    end
  end

  describe "keys that could reach outside the store" do
    test "answers 404 without asking the service for a URL" do
      plug_opts = Redirect.init(service: {CapturingService, test_pid: self()})

      # The rules for such keys are tested in key_test.exs; a CRLF must not
      # reach a response header
      for path_info <- [["..", "secret.txt"], ["/etc/passwd"], ["a\r\nx-injected: 1"]] do
        conn = Redirect.call(%{conn(:get, "/") | path_info: path_info}, plug_opts)

        assert conn.status == 404, "expected 404 for #{inspect(path_info)}"
        assert header(conn, "location") == nil
        assert header(conn, "x-content-type-options") == "nosniff"
        refute_received {:url_called, _, _}
      end
    end

    test "answers 404 before the signature is checked" do
      assert call("/../secret.txt", secret: @secret).status == 404
    end

    test "still redirects for a key that the write-side rules now reject" do
      plug_opts = Redirect.init(service: {CapturingService, test_pid: self()})
      conn = Redirect.call(%{conn(:get, "/") | path_info: ["back\\slash.txt"]}, plug_opts)

      assert conn.status == 302
      assert_received {:url_called, "back\\slash.txt", _}
    end
  end
end
