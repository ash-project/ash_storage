defmodule AshStorage.Plug.ProxyTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [source: 1]

  import AshStorage.Test.PlugHelpers, only: [header: 2]

  import Plug.Test

  alias AshStorage.Plug.Proxy

  import AshStorage.Test.SignedUrls

  defmodule RecordingService do
    @moduledoc false
    # Tells the test process about every download it is asked for.
    use AshStorage.Test.StubService

    @impl true
    def capabilities(_ctx), do: [:serve_by_key]

    @impl true
    def stream(key, ctx, _opts) do
      send(Keyword.fetch!(ctx.service_opts, :test_pid), {:download_called, key})
      {:ok, ["data"]}
    end

    @impl true
    def url(key, _ctx, _options), do: {:ok, "https://example.test/#{key}"}
  end

  defmodule CountingService do
    @moduledoc false
    # Yields the chunks of :chunks, and tells the test process about each
    # chunk read and about the stream's end. A chunk `:fail` raises.
    use AshStorage.Test.StubService

    @impl true
    def capabilities(_ctx), do: [:serve_by_key]

    @impl true
    def stream(key, ctx, _opts) do
      test_pid = Keyword.fetch!(ctx.service_opts, :test_pid)

      {:ok,
       Stream.resource(
         fn -> Keyword.fetch!(ctx.service_opts, :chunks) end,
         fn
           [] ->
             {:halt, []}

           [:fail | _] ->
             raise %AshStorage.Error.Unavailable{operation: :stream, key: key, reason: :closed}

           [chunk | rest] ->
             send(test_pid, {:read, chunk})
             {[chunk], rest}
         end,
         fn _ -> send(test_pid, :stream_closed) end
       )}
    end
  end

  defmodule LeavingClient do
    @moduledoc false
    # The adapter of a connection whose client has left once the response
    # started
    def send_chunked({adapter, state}, status, headers) do
      {:ok, body, state} = adapter.send_chunked(state, status, headers)
      {:ok, body, {adapter, state}}
    end

    def chunk(_payload, _body), do: {:error, :closed}
  end

  defp call(path, opts \\ []), do: request(:get, path, opts)

  defp request(method, path, opts \\ []) do
    plug_opts =
      Proxy.init(
        Keyword.merge(
          [service: {AshStorage.Service.Test, []}],
          opts
        )
      )

    conn(method, path)
    |> Proxy.call(plug_opts)
  end

  defp upload(key, data \\ "data") do
    AshStorage.Service.Test.upload(key, source(data), AshStorage.Service.Context.new([]))
  end

  describe "proxying files" do
    test "serves file from storage service" do
      ctx = AshStorage.Service.Context.new([])
      AshStorage.Service.Test.upload("test/file.txt", source("proxy content"), ctx)

      conn = call("/test/file.txt")
      assert conn.status == 200
      assert conn.resp_body == "proxy content"
      assert header(conn, "x-content-type-options") == "nosniff"
      assert header(conn, "content-disposition") == "attachment"
    end

    test "sets content-type from key extension" do
      ctx = AshStorage.Service.Context.new([])
      AshStorage.Service.Test.upload("photo.jpg", source("image data"), ctx)

      conn = call("/photo.jpg")
      assert conn.status == 200
      [content_type] = Plug.Conn.get_resp_header(conn, "content-type")
      assert content_type =~ "image/jpeg"
    end

    test "returns 404 for empty path" do
      conn = call("/")
      assert conn.status == 404
    end
  end

  describe "sending as it reads" do
    defp counting(chunks), do: [service: {CountingService, test_pid: self(), chunks: chunks}]

    test "the file is sent chunk by chunk, without Content-Length" do
      conn = call("/file.txt", counting(["a", "b", "c"]))

      assert conn.status == 200
      assert conn.state == :chunked
      assert conn.resp_body == "abc"
      assert header(conn, "content-length") == nil
      assert header(conn, "content-disposition") == "attachment"
      assert_received :stream_closed
    end

    test "an empty file is an empty response" do
      conn = call("/file.txt", counting([]))

      assert conn.status == 200
      assert conn.resp_body == ""
    end

    test "a HEAD opens the file and reads nothing" do
      conn = request(:head, "/file.txt", counting(["a", "b"]))

      assert conn.status == 200
      assert header(conn, "content-length") == nil
      assert_received :stream_closed
      refute_received {:read, _}
    end

    test "a client that leaves stops the read" do
      opts = Proxy.init(counting(["a", "b", "c"]))
      conn = conn(:get, "/file.txt")
      conn = %{conn | adapter: {LeavingClient, conn.adapter}}

      Proxy.call(conn, opts)

      assert_received {:read, "a"}
      assert_received :stream_closed
      refute_received {:read, "b"}
    end

    test "a failure before the first chunk is a 502" do
      conn = call("/file.txt", counting([:fail]))

      assert conn.status == 502
      assert_received :stream_closed
    end

    test "a failure after the first chunk is raised, not a complete response" do
      assert_raise AshStorage.Error.Unavailable, fn ->
        call("/file.txt", counting(["a", :fail]))
      end

      assert_received {:read, "a"}
      assert_received :stream_closed
    end
  end

  describe "signed URLs" do
    @secret "proxy-secret-key-32bytes!!!!!!!!"

    test "serves a file with a valid token" do
      upload("secret.txt", "secret data")

      conn = call(signed_path("secret.txt", @secret), secret: @secret)
      assert conn.status == 200
      assert conn.resp_body == "secret data"
    end

    # The cases a token can fail on are tested once, for SignedRequest.verify/3
    test "rejects a token the signed request check refuses, without a download" do
      path = rejected_paths("secret.txt", @secret)["a token for another key"]
      conn = call(path, service: {RecordingService, test_pid: self()}, secret: @secret)

      assert conn.status == 403
      assert conn.resp_body == "Forbidden"
      assert header(conn, "x-content-type-options") == "nosniff"
      refute_received {:download_called, _}
    end

    test "passes :max_lifetime_seconds to the check" do
      upload("file.txt")
      path = signed_path("file.txt", @secret, expires_in: 3600)
      assert call(path, secret: @secret, max_lifetime_seconds: 600).status == 403
    end

    test "parameters added to a signed URL do not change the response (#68)" do
      upload("page.html", "<script>alert(1)</script>")
      added = "&disposition=attachment&filename=#{URI.encode_www_form(~s(a.txt"; x="y))}"

      conn = call(signed_path("page.html", @secret) <> added, secret: @secret)
      assert conn.status == 200
      assert header(conn, "content-disposition") == "attachment"

      signed = signed_path("page.html", @secret, disposition: "attachment", filename: "page.html")

      for path <- [signed, signed <> "&filename=invoice.pdf"] do
        conn = call(path, secret: @secret, inline: ["text/html"])
        assert header(conn, "content-disposition") == ~s(attachment; filename="page.html")
      end
    end

    test "on an unsigned mount the filename parameter does not choose the content type" do
      upload("abc123", "<script>alert(1)</script>")

      conn = call("/abc123?filename=evil.html", inline: ["text/html"])
      assert conn.status == 200
      assert header(conn, "content-type") =~ "application/octet-stream"
      assert header(conn, "content-disposition") =~ "attachment"
    end

    test "an unsigned filename parameter does not choose the content type" do
      upload("abc123", "<script>alert(1)</script>")
      path = signed_path("abc123", @secret) <> "&filename=evil.html"

      conn = call(path, secret: @secret, inline: ["text/html"])
      assert conn.status == 200
      assert header(conn, "content-type") =~ "application/octet-stream"
      assert header(conn, "content-disposition") == "attachment"
    end

    test "the content type comes from the token" do
      upload("abc123")

      path = signed_path("abc123", @secret, content_type: "image/png")

      conn = call(path, secret: @secret, inline: :images)
      assert header(conn, "content-type") =~ "image/png"
      assert header(conn, "content-disposition") == "inline"

      conn = call(path, secret: @secret)
      assert header(conn, "content-type") =~ "image/png"
      assert header(conn, "content-disposition") == "attachment"

      conn =
        call(signed_path("abc123", @secret, filename: "photo.png"),
          secret: @secret,
          inline: :images
        )

      assert header(conn, "content-type") =~ "image/png"
      assert header(conn, "content-disposition") == ~s(inline; filename="photo.png")
    end
  end

  describe "response headers" do
    @secret "proxy-secret-key-32bytes!!!!!!!!"

    test "an uploaded HTML page downloads instead of rendering" do
      upload("page.html", "<script>alert(document.domain)</script>")

      conn = call(signed_path("page.html", @secret), secret: @secret)
      assert conn.status == 200
      assert header(conn, "content-type") =~ "text/html"
      assert header(conn, "content-disposition") == "attachment"
      assert header(conn, "x-content-type-options") == "nosniff"
    end

    test "an explicit list allows only the listed types" do
      upload("doc.pdf")
      upload("photo.png")

      opts = [inline: ["application/pdf"]]
      assert header(call("/doc.pdf", opts), "content-disposition") == "inline"
      assert header(call("/photo.png", opts), "content-disposition") == "attachment"
    end

    test "a request cannot widen the policy" do
      upload("page.html")

      for opts <- [[], [inline: :images]] do
        conn = call("/page.html?disposition=inline", opts)
        assert header(conn, "content-disposition") == "attachment"
      end
    end

    test "an inline response carries the filename" do
      upload("photo.png")

      conn = call("/photo.png?filename=photo.png", inline: :images)
      assert header(conn, "content-disposition") == ~s(inline; filename="photo.png")
    end

    test "only GET and HEAD are answered" do
      upload("file.txt", "secret bytes")

      for method <- [:post, :put, :patch, :delete, :options] do
        conn = request(method, "/file.txt")
        assert conn.status == 405
        assert header(conn, "allow") == "GET, HEAD"
        assert header(conn, "x-content-type-options") == "nosniff"
        refute conn.resp_body == "secret bytes"
      end

      get = call("/file.txt")
      head = request(:head, "/file.txt")
      assert head.status == 200
      assert head.resp_body == ""
      assert header(head, "content-type") == header(get, "content-type")
      assert header(head, "content-disposition") == header(get, "content-disposition")
    end

    test "uses :content_type_fallback for keys without an extension" do
      upload("abc123")
      upload("photo.png")

      assert header(call("/abc123", content_type_fallback: "text/plain"), "content-type") =~
               "text/plain"

      assert header(call("/abc123"), "content-type") =~ "application/octet-stream"

      assert header(call("/photo.png", content_type_fallback: "text/plain"), "content-type") =~
               "image/png"

      conn = call("/abc123", content_type_fallback: "image/png", inline: :images)
      assert header(conn, "content-type") =~ "image/png"
      assert header(conn, "content-disposition") == "inline"
    end

    test "error responses carry nosniff" do
      upload("file.txt")

      for {conn, status} <- [
            {call("/missing.txt"), 404},
            {call("/"), 404},
            {call("/file.txt", secret: @secret), 403}
          ] do
        assert conn.status == status
        assert header(conn, "x-content-type-options") == "nosniff"
      end
    end
  end

  describe "keys that could reach outside the store" do
    # `path_info` is set directly: a router hands the plug raw segments, and a
    # plug in front of the mount may have decoded them.
    defp call_with_path_info(path_info, opts \\ []) do
      opts = Keyword.put_new(opts, :service, {RecordingService, test_pid: self()})
      conn = %{conn(:get, "/") | path_info: path_info}
      Proxy.call(conn, Proxy.init(opts))
    end

    test "answers 404 without calling the service" do
      # The rules for such keys are tested in key_test.exs
      for path_info <- [["..", "secret.txt"], ["/etc/passwd"]] do
        conn = call_with_path_info(path_info)

        assert conn.status == 404, "expected 404 for #{inspect(path_info)}"
        assert header(conn, "x-content-type-options") == "nosniff"
        refute_received {:download_called, _}
      end
    end

    test "answers 404 before the signature is checked" do
      assert call_with_path_info(["..", "secret.txt"], secret: @secret).status == 404
    end

    test "a key that is not a file over the Disk service is a 404", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "a-dir"))
      File.write!(Path.join(root, "a-file.txt"), "data")

      service = {AshStorage.Service.Disk, root: root, base_url: "/files"}

      # a directory, a path below a file, and a key with nothing under it
      for path <- ["/a-dir", "/a-file.txt/below", "/missing.txt"] do
        assert call(path, service: service).status == 404, "expected 404 for #{path}"
      end
    end

    test "any other error of the service is a 502", %{tmp_dir: root} do
      path = Path.join(root, "locked.txt")
      File.write!(path, "data")
      File.chmod!(path, 0o000)
      on_exit(fn -> File.chmod(path, 0o600) end)

      service = {AshStorage.Service.Disk, root: root, base_url: "/files"}

      assert call("/locked.txt", service: service).status == 502
    end

    test "still serves keys that the write-side rules now reject" do
      for key <- ["back\\slash.txt", "a/./b.txt", "trailing.txt/"] do
        conn = call_with_path_info(String.split(key, "/"))

        assert conn.status == 200, "expected 200 for #{inspect(key)}"
        assert_received {:download_called, ^key}
      end
    end
  end
end
