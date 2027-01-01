defmodule AshStorage.Plug.BlobsTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [source: 1, signing_secret: 0]
  import AshStorage.Test.PlugHelpers, only: [header: 2]
  import ExUnit.CaptureLog
  import Plug.Test

  alias AshStorage.Operations
  alias AshStorage.Pipeline.Rows
  alias AshStorage.Plug.Blobs
  alias AshStorage.Service.Context
  alias AshStorage.Token

  defmodule ChunkService do
    @moduledoc false
    # Yields the chunks the test put under the key in its process
    # dictionary, which the plug reads in the same process; a chunk `:fail`
    # raises. Tells the test about the stream, each chunk read and the
    # stream's end.
    use AshStorage.Test.StubService

    @impl true
    def capabilities(_ctx), do: []

    @impl true
    def stream(key, _ctx, _opts) do
      send(self(), {:stream, key})

      case Process.get({__MODULE__, key}) do
        nil ->
          {:error, %AshStorage.Error.NotFound{operation: :stream, key: key}}

        {:error, error} ->
          {:error, error}

        chunks ->
          {:ok,
           Stream.resource(
             fn -> chunks end,
             fn
               [] ->
                 {:halt, []}

               [:fail | _] ->
                 raise %AshStorage.Error.Unavailable{
                   operation: :stream,
                   key: key,
                   reason: :closed
                 }

               [chunk | rest] ->
                 send(self(), {:read, chunk})
                 {[chunk], rest}
             end,
             fn _ -> send(self(), :stream_closed) end
           )}
      end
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

  defmodule EmptyRangeService do
    @moduledoc false
    # Grants `:range` and yields nothing, whatever is asked
    use AshStorage.Test.StubService

    @impl true
    def capabilities(_ctx), do: [:range]

    @impl true
    def stream(_key, _ctx, _opts), do: {:ok, []}
  end

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      attachment: false,
      base_url: "/blobs",
      services: [
        chunked: {AshStorage.Plug.BlobsTest.ChunkService, []},
        empty_range: {AshStorage.Plug.BlobsTest.EmptyRangeService, []}
      ]
  end

  defmodule TenantStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      attachment: false,
      base_url: "/blobs",
      multitenancy: :context
  end

  # A second blob resource with the same secret
  defmodule OtherStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources, attachment: false
  end

  # Policies that need an actor, without a bypass for the library
  defmodule ActorStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources, attachment: false, policies: :actor
  end

  # URLs from `blob_url/2` live ten minutes, or a minute
  defmodule TenMinutes do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      attachment: false,
      base_url: "/blobs",
      app_url_lifetime: {10, :minute}
  end

  defmodule OneMinute do
    @moduledoc false
    use AshStorage.Test.StorageResources, attachment: false, app_url_lifetime: {1, :minute}
  end

  # Rows that allow nothing but the library's calls, and a primary read that
  # returns no rows
  defmodule DenyStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      attachment: false,
      policies: :deny,
      primary_read: :nothing
  end

  defmodule NoSecret do
    @moduledoc false
    use AshStorage.Test.StorageResources, attachment: false, signing_secret: nil
  end

  @opts [blob_resource: Storage.Blob]

  defp stored!(data, attrs \\ %{}, opts \\ []) do
    {resource, opts} = Keyword.pop(opts, :resource, Storage.Blob)

    attrs =
      Map.merge(
        %{
          key: "blobs/#{System.unique_integer([:positive])}",
          filename: "report.pdf",
          content_type: "application/pdf",
          byte_size: byte_size(data),
          service_name: "test"
        },
        attrs
      )

    if attrs.service_name == "test" do
      {:ok, _} = AshStorage.Service.Test.upload(attrs.key, source(data), Context.new([]))
    end

    {:ok, blob} = Rows.create_blob(resource, attrs, :stored, opts)
    blob
  end

  defp chunked!(chunks, byte_size, attrs \\ %{}) do
    blob = stored!("", Map.merge(%{service_name: "chunked", byte_size: byte_size}, attrs))
    Process.put({ChunkService, blob.key}, chunks)
    blob
  end

  # The path below the mount of a URL of the blob: a token of the blob and
  # its resource, with the disposition and tenant given, and the filename
  defp path(blob, opts \\ []) do
    claims =
      %{"b" => blob_id(blob), "m" => inspect(blob.__struct__)}
      |> put_claim("d", opts[:disposition])
      |> put_claim("n", opts[:tenant])

    token = token(claims, Keyword.take(opts, [:expires_in]))
    "/" <> token <> "/" <> URI.encode(blob.filename, &URI.char_unreserved?/1)
  end

  defp put_claim(claims, _name, nil), do: claims
  defp put_claim(claims, name, value), do: Map.put(claims, name, to_string(value))

  defp request(path, opts \\ @opts, method \\ :get),
    do: Blobs.call(conn(method, path), Blobs.init(opts))

  # A token of the claims given, for a blob of `Storage.Blob` unless they
  # name another resource
  defp token(claims, opts \\ []) do
    claims = Map.put_new(claims, "m", inspect(Storage.Blob))
    Token.sign(claims, signing_secret(), [purpose: :serve_blob] ++ opts)
  end

  defp blob_id(blob), do: to_string(blob.id)

  # A token with the claims given, signed with the test secret, which
  # `Token.sign/3` would refuse to make
  defp crafted(claims) do
    payload =
      claims
      |> Map.put_new("m", inspect(Storage.Blob))
      |> Map.merge(%{"p" => "serve_blob", "i" => now(), "e" => now() + 60})
      |> Jason.encode!()
      |> Base.url_encode64(padding: false)

    signature =
      :crypto.mac(:hmac, :sha256, signing_secret(), "v1." <> payload)
      |> Base.url_encode64(padding: false)

    "v1." <> payload <> "." <> signature
  end

  # A token signed with the test secret whose claims are exactly `payload`
  defp signed_without_resource(payload) do
    payload = payload |> Jason.encode!() |> Base.url_encode64(padding: false)

    signature =
      :crypto.mac(:hmac, :sha256, signing_secret(), "v1." <> payload)
      |> Base.url_encode64(padding: false)

    "v1." <> payload <> "." <> signature
  end

  defp now, do: System.system_time(:second)

  describe "a GET" do
    test "sends the file with the headers of its row, and logs nothing" do
      blob = stored!("%PDF-1.7 data")
      {conn, log} = with_log(fn -> request(path(blob)) end)

      assert log == ""
      assert conn.status == 200
      assert conn.resp_body == "%PDF-1.7 data"
      assert conn.state == :chunked
      assert header(conn, "content-type") == "application/pdf; charset=utf-8"
      assert header(conn, "content-disposition") == ~s(attachment; filename="report.pdf")
      assert header(conn, "content-length") == "13"
      assert header(conn, "x-content-type-options") == "nosniff"
      assert header(conn, "cache-control") == "private, no-cache"
      assert header(conn, "referrer-policy") == "no-referrer"
      assert conn.halted
    end

    test "is answered at a URL from `Operations.blob_url/2`" do
      blob = stored!("data")
      {:ok, "/blobs" <> path} = Operations.blob_url(blob, serve_through: :app)
      conn = request(path)

      assert conn.status == 200
      assert conn.resp_body == "data"
    end

    test "is answered with or without the name, whatever the name" do
      blob = stored!("data")
      [_, token | _] = String.split(path(blob), "/")

      assert request("/" <> token).status == 200
      assert request("/" <> token <> "/other.exe").status == 200
    end

    test "sends the chunks as the service yields them" do
      blob = chunked!(["ab", "cd", "e"], 5)
      conn = request(path(blob))

      assert conn.status == 200
      assert conn.resp_body == "abcde"
      assert header(conn, "content-length") == "5"
      assert_received :stream_closed
    end

    test "takes the content type from the filename when the row has none" do
      blob = stored!("png", %{content_type: nil, filename: "a.png"})
      conn = request(path(blob), @opts ++ [inline: :images])

      assert header(conn, "content-type") == "image/png; charset=utf-8"
      assert header(conn, "content-disposition") == ~s(inline; filename="a.png")
    end

    test "reads the blob as the library does, whatever the resource's policies" do
      {:ok, _} = AshStorage.Service.Test.upload("deny/1", source("data"), Context.new([]))

      {:ok, blob} =
        Rows.create_blob(
          DenyStorage.Blob,
          %{key: "deny/1", filename: "d.txt", byte_size: 4, service_name: "test"},
          :stored,
          authorize?: false
        )

      conn = request(path(blob), blob_resource: DenyStorage.Blob)

      assert conn.status == 200
      assert conn.resp_body == "data"

      {:ok, _} = AshStorage.Service.Test.upload("actor/1", source("data"), Context.new([]))

      {:ok, blob} =
        Rows.create_blob(
          ActorStorage.Blob,
          %{key: "actor/1", filename: "a.txt", byte_size: 4, service_name: "test"},
          :stored,
          authorize?: false
        )

      conn = request(path(blob), blob_resource: ActorStorage.Blob)

      assert conn.status == 200
      assert conn.resp_body == "data"
    end
  end

  describe "the disposition" do
    setup do
      %{
        png: stored!("png", %{content_type: "image/png", filename: "a.png"}),
        pdf: stored!("pdf", %{content_type: "application/pdf", filename: "b.pdf"})
      }
    end

    test "is inline for a type in `:inline`, and a download for any other",
         %{png: png, pdf: pdf} do
      opts = @opts ++ [inline: ["image/png"]]

      assert header(request(path(png), opts), "content-disposition") ==
               ~s(inline; filename="a.png")

      assert header(request(path(pdf), opts), "content-disposition") ==
               ~s(attachment; filename="b.pdf")
    end

    test "is a download when the URL asks for one, whatever the type", %{png: png, pdf: pdf} do
      opts = @opts ++ [inline: ["image/png"]]

      for blob <- [png, pdf] do
        conn = request(path(blob, disposition: :attachment), opts)
        assert header(conn, "content-disposition") =~ ~r/\Aattachment; /
      end
    end

    test "is inline when the URL asks for it only for a type in `:inline`",
         %{png: png, pdf: pdf} do
      opts = @opts ++ [inline: ["image/png"]]

      assert header(request(path(png, disposition: :inline), opts), "content-disposition") ==
               ~s(inline; filename="a.png")

      assert header(request(path(pdf, disposition: :inline), opts), "content-disposition") ==
               ~s(attachment; filename="b.pdf")
    end

    test "names the file with the row's filename, made safe for the header" do
      blob = stored!("x", %{filename: "a \"b\".pdf"})

      assert header(request(path(blob)), "content-disposition") ==
               ~s(attachment; filename="a b.pdf")
    end
  end

  describe "a HEAD" do
    test "is answered from the row, without asking the service" do
      # the service has no chunks for the key: a read would be NotFound
      blob = stored!("", %{service_name: "chunked", byte_size: 42})
      conn = request(path(blob), @opts, :head)

      assert conn.status == 200
      assert header(conn, "content-length") == "42"
      assert header(conn, "content-type") == "application/pdf; charset=utf-8"
      assert header(conn, "cache-control") == "private, no-cache"
      assert header(conn, "referrer-policy") == "no-referrer"
      refute_received {:stream, _}
    end

    defmodule BehindHead do
      @moduledoc false
      use Plug.Builder

      plug(Plug.Head)
      plug(Blobs, blob_resource: AshStorage.Plug.BlobsTest.Storage.Blob)
    end

    test "behind `Plug.Head` is a GET to the plug, which reads the file" do
      blob = chunked!(["data"], 4)
      key = blob.key
      conn = BehindHead.call(conn(:head, path(blob)), BehindHead.init([]))

      assert conn.status == 200
      assert header(conn, "content-length") == "4"
      assert_received {:stream, ^key}
      assert_received {:read, "data"}
    end
  end

  describe "a request that is refused" do
    test "by method gets 405" do
      blob = stored!("data")

      for method <- [:post, :put, :delete] do
        conn = request(path(blob), @opts, method)
        assert conn.status == 405
        assert header(conn, "allow") == "GET, HEAD"
        assert header(conn, "x-content-type-options") == "nosniff"
      end
    end

    test "without a token, or with more than a name after it, gets 404" do
      blob = chunked!(["data"], 4)

      for path <- ["/", path(blob) <> "/more"] do
        conn = request(path)
        assert conn.status == 404
        assert header(conn, "x-content-type-options") == "nosniff"
      end

      refute_received {:stream, _}
    end

    test "with a token that does not verify gets 403" do
      blob = stored!("data")
      good = token(%{"b" => blob_id(blob)})
      [version, payload, signature] = String.split(good, ".")

      other_secret =
        Token.sign(
          %{"b" => blob_id(blob), "m" => inspect(Storage.Blob)},
          "another-secret-0123456789abcdef",
          purpose: :serve_blob
        )

      expired = token(%{"b" => blob_id(blob)}, issued_at: now() - 7200, expires_in: 3600)
      download = Token.sign(%{"s" => blob.key}, signing_secret(), purpose: :download)

      attach =
        Token.sign(%{"b" => blob_id(blob)}, signing_secret(), purpose: :attach_blob)

      for token <- [
            "not-a-token",
            Enum.join([version, payload, String.reverse(signature)], "."),
            other_secret,
            expired,
            download,
            attach
          ] do
        assert request("/" <> token <> "/report.pdf").status == 403
      end

      assert request("/" <> good <> "/report.pdf").status == 200
    end

    test "with a token issued for longer than `:max_lifetime_seconds` gets 403" do
      blob = stored!("data", %{}, resource: OneMinute.Blob)
      opts = [blob_resource: OneMinute.Blob, max_lifetime_seconds: 60]

      assert request(path(blob, expires_in: 120), opts).status == 403
      assert request(path(blob, expires_in: 60), opts).status == 200
    end

    test "with a URL from `blob_url/2` made for longer than the cap gets 403" do
      blob = stored!("data", %{}, resource: TenMinutes.Blob)
      opts = [blob_resource: TenMinutes.Blob, max_lifetime_seconds: 600]

      {:ok, "/blobs" <> path} = Operations.blob_url(blob, serve_through: :app)
      assert request(path, opts).status == 200

      {:ok, "/blobs" <> path} = Operations.blob_url(blob, serve_through: :app, expires_in: 601)
      assert request(path, opts).status == 403
    end

    test "with a token that names only part of a variant gets 403, not the blob" do
      blob = stored!("data")

      for claims <- [%{"r" => "MyApp.Post"}, %{"a" => "cover"}, %{"v" => "thumb"}] do
        token = token(Map.put(claims, "b", blob_id(blob)))
        assert request("/" <> token).status == 403
      end

      assert request("/" <> token(%{"b" => blob_id(blob)})).status == 200
    end

    test "with a token of another blob resource, or of none, gets 403" do
      blob = stored!("data")

      # a row of the other resource with the same primary key
      Ash.Seed.seed!(OtherStorage.Blob, %{
        id: blob.id,
        key: blob.key,
        filename: "o.txt",
        byte_size: 4,
        service_name: "test",
        state: :stored
      })

      other = token(%{"b" => blob_id(blob), "m" => inspect(OtherStorage.Blob)})
      assert request("/" <> other).status == 403
      assert request("/" <> other, blob_resource: OtherStorage.Blob).status == 200
      assert request(path(blob), blob_resource: OtherStorage.Blob).status == 403

      assert request("/" <> crafted(%{"b" => blob_id(blob), "m" => Atom.to_string(Storage.Blob)})).status ==
               403

      payload = %{"b" => blob_id(blob), "p" => "serve_blob", "i" => now(), "e" => now() + 60}
      assert request("/" <> signed_without_resource(payload)).status == 403
    end

    test "with a tenant that is not a string gets 403" do
      blob = stored!("data")

      for tenant <- [1, nil, ["org_a"], %{"id" => "org_a"}] do
        token = crafted(%{"b" => blob_id(blob), "n" => tenant})
        assert request("/" <> token).status == 403
      end
    end

    test "for a blob that is missing, pending or purging gets 404" do
      # each with a file the service would give, and report the read of
      %{key: stored_key} = stored = chunked!(["data"], 4)

      {:ok, pending} =
        Rows.create_blob(
          Storage.Blob,
          %{key: "pending/1", filename: "p.txt", service_name: "chunked", byte_size: 4},
          :pending,
          []
        )

      Process.put({ChunkService, pending.key}, ["data"])

      purging =
        chunked!(["data"], 4)
        |> Ash.Changeset.for_update(:update_blob, %{})
        |> Ash.Changeset.force_change_attribute(:state, :purging)
        |> Ash.update!(authorize?: false)

      missing = token(%{"b" => Ash.UUID.generate()})
      not_a_key = token(%{"b" => "not-a-uuid"})

      for path <- [path(pending), path(purging), "/" <> missing, "/" <> not_a_key] do
        assert request(path).status == 404
      end

      refute_received {:stream, _}

      assert request(path(stored)).status == 200
      assert_received {:stream, ^stored_key}
    end
  end

  describe "a tenant's blob" do
    setup do
      data = "tenant data"
      key = "tenant/#{System.unique_integer([:positive])}"
      {:ok, _} = AshStorage.Service.Test.upload(key, source(data), Context.new([]))

      {:ok, blob} =
        Rows.create_blob(
          TenantStorage.Blob,
          %{
            key: key,
            filename: "t.txt",
            content_type: "text/plain",
            byte_size: byte_size(data),
            service_name: "test"
          },
          :stored,
          tenant: "org_a"
        )

      %{blob: blob}
    end

    test "is served with a token of its tenant", %{blob: blob} do
      conn = request(path(blob, tenant: "org_a"), blob_resource: TenantStorage.Blob)

      assert conn.status == 200
      assert conn.resp_body == "tenant data"
    end

    test "is served at a URL from `Operations.blob_url/2` of its tenant", %{blob: blob} do
      {:ok, "/blobs" <> path} = Operations.blob_url(blob, serve_through: :app, tenant: "org_a")
      conn = request(path, blob_resource: TenantStorage.Blob)

      assert conn.status == 200
      assert conn.resp_body == "tenant data"
    end

    test "is not served with another tenant's token, or with none", %{blob: blob} do
      for claims <- [%{"n" => "org_b"}, %{}] do
        claims = Map.merge(claims, %{"b" => blob_id(blob), "m" => inspect(TenantStorage.Blob)})
        token = token(claims)
        assert request("/" <> token, blob_resource: TenantStorage.Blob).status == 404
      end
    end
  end

  describe "a blob the service cannot serve" do
    test "whose service cannot be resolved gets 502, logged" do
      blob = stored!("", %{service_name: "removed"})

      log =
        capture_log(fn ->
          conn = request(path(blob))
          assert conn.status == 502
          assert header(conn, "content-length") == nil
        end)

      assert log =~ "AshStorage.Plug.Blobs could not serve the blob #{inspect(blob.id)}"
      assert log =~ "its service cannot be resolved"
    end

    test "whose file is missing gets 404, logged" do
      blob = stored!("", %{service_name: "chunked", byte_size: 4})

      log =
        capture_log(fn ->
          conn = request(path(blob))
          assert conn.status == 404
          assert header(conn, "content-length") == nil
          assert header(conn, "content-disposition") == nil
        end)

      assert log =~ "its service has no file for it"
    end

    test "that fails before the first chunk gets 502, logged" do
      blob = chunked!([:fail], 4)

      log = capture_log(fn -> assert request(path(blob)).status == 502 end)
      assert log =~ "its service failed"
      assert_received :stream_closed

      blob = chunked!({:error, %AshStorage.Error.Unavailable{reason: :pool_timeout}}, 4)

      log = capture_log(fn -> assert request(path(blob)).status == 502 end)
      assert log =~ ":pool_timeout"
    end

    test "that fails after the first chunk raises, and the response is not completed" do
      blob = chunked!(["ab", :fail], 4)

      assert_raise AshStorage.Error.Unavailable, fn -> request(path(blob)) end
      assert_received {:read, "ab"}
      assert_received :stream_closed
    end

    test "whose client leaves stops the read" do
      blob = chunked!(["a", "b", "c"], 3)
      conn = conn(:get, path(blob))

      Blobs.call(%{conn | adapter: {LeavingClient, conn.adapter}}, Blobs.init(@opts))

      assert_received {:read, "a"}
      assert_received :stream_closed
      refute_received {:read, "b"}
    end
  end

  describe "the count" do
    test "raises and logs a file that ends short of the row's byte_size" do
      blob = chunked!(["ab", "cd"], 6)

      log =
        capture_log(fn ->
          error = assert_raise RuntimeError, fn -> request(path(blob)) end
          assert Exception.message(error) =~ "its file ended after 4 bytes"
        end)

      assert log =~ "cut the response for the blob #{inspect(blob.id)}"
      assert log =~ "its byte_size is 6"
    end

    test "cuts and logs a file that runs past the row's byte_size" do
      for {chunks, size} <- [{["abc", "def"], 4}, {["ab", "cd", "ef"], 4}, {["ab"], 0}] do
        blob = chunked!(chunks, size)

        log =
          capture_log(fn ->
            conn = request(path(blob))
            assert conn.status == 200
            assert conn.resp_body == binary_part(Enum.join(chunks), 0, size)
            assert header(conn, "content-length") == Integer.to_string(size)
          end)

        assert log =~ "cut the response for the blob #{inspect(blob.id)}"
        assert log =~ "at its byte_size, #{size} bytes: its file is longer"
        assert_received :stream_closed
      end
    end

    test "answers 502 to an empty file where the row has a size, logged" do
      blob = chunked!([], 4)

      log =
        capture_log(fn ->
          conn = request(path(blob))
          assert conn.status == 502
          assert header(conn, "content-length") == nil
        end)

      assert log =~ "could not serve the blob #{inspect(blob.id)}"
      assert log =~ "its file is empty, and its byte_size is 4"
    end

    test "sends an empty file" do
      blob = chunked!([], 0)
      conn = request(path(blob))

      assert conn.status == 200
      assert conn.resp_body == ""
      assert header(conn, "content-length") == "0"
    end
  end

  defp checksum(data), do: "sha256:" <> Base.encode64(:crypto.hash(:sha256, data))

  defp request_with(path, headers, method \\ :get, opts \\ @opts) do
    conn =
      Enum.reduce(headers, conn(method, path), fn {name, value}, conn ->
        Plug.Conn.put_req_header(conn, name, value)
      end)

    Blobs.call(conn, Blobs.init(opts))
  end

  describe "the entity tag" do
    test "is the row's checksum in quotes" do
      blob = stored!("0123456789", %{checksum: checksum("0123456789")})
      conn = request(path(blob))

      assert header(conn, "etag") == ~s("#{checksum("0123456789")}")
      assert header(request(path(blob), @opts, :head), "etag") == header(conn, "etag")
    end

    test "is left out for a row without a checksum" do
      assert header(request(path(stored!("data"))), "etag") == nil
    end

    test "is left out for a checksum that cannot be an entity tag" do
      blob =
        stored!("data")
        |> Ash.Changeset.for_update(:update_blob, %{})
        |> Ash.Changeset.force_change_attribute(:checksum, ~s(sha256:a "b"))
        |> Ash.update!(authorize?: false)

      conn = request(path(blob))

      assert conn.status == 200
      assert header(conn, "etag") == nil
    end
  end

  describe "`If-None-Match`" do
    setup do
      blob = chunked!(["0123456789"], 10, %{checksum: checksum("0123456789")})
      %{blob: blob, etag: ~s("#{checksum("0123456789")}")}
    end

    test "that matches gets 304, without asking the service", %{blob: blob, etag: etag} do
      for value <- [etag, "W/" <> etag, ~s("other", #{etag}), "*"], method <- [:get, :head] do
        conn = request_with(path(blob), [{"if-none-match", value}], method)

        assert conn.status == 304
        # the test adapter leaves the body out for a HEAD
        if method == :get, do: assert(conn.resp_body == "")
        assert header(conn, "etag") == etag
        assert header(conn, "cache-control") == "private, no-cache"
        assert header(conn, "content-disposition") == nil
        assert header(conn, "content-length") == nil
      end

      refute_received {:stream, _}
    end

    test "that does not match gets the file", %{blob: blob} do
      conn = request_with(path(blob), [{"if-none-match", ~s("other")}])

      assert conn.status == 200
      assert conn.resp_body == "0123456789"
    end

    test "is weighed before `Range`", %{etag: etag} do
      blob = stored!("0123456789", %{checksum: checksum("0123456789")})
      conn = request_with(path(blob), [{"if-none-match", etag}, {"range", "bytes=20-"}])

      assert conn.status == 304
    end

    test "never matches a row without a checksum but for `*`" do
      blob = stored!("data")

      assert request_with(path(blob), [{"if-none-match", ~s("")}]).status == 200
      assert request_with(path(blob), [{"if-none-match", "*"}]).status == 304
    end
  end

  describe "a range" do
    setup do
      %{blob: stored!("0123456789", %{checksum: checksum("0123456789")})}
    end

    test "is announced for a service that grants :range", %{blob: blob} do
      assert header(request(path(blob)), "accept-ranges") == "bytes"
      assert header(request(path(chunked!(["ab"], 2))), "accept-ranges") == nil
    end

    test "is neither announced nor weighed for a row without a byte_size" do
      blob = stored!("0123456789", %{byte_size: nil})
      conn = request_with(path(blob), [{"range", "bytes=2-5"}])

      assert conn.status == 200
      assert conn.resp_body == "0123456789"
      assert header(conn, "accept-ranges") == nil
      assert header(conn, "content-range") == nil
    end

    test "in each of its three forms gets 206 with that part", %{blob: blob} do
      for {range, body, content_range} <- [
            {"bytes=2-5", "2345", "bytes 2-5/10"},
            {"bytes=7-", "789", "bytes 7-9/10"},
            {"bytes=-3", "789", "bytes 7-9/10"},
            {"bytes=8-100", "89", "bytes 8-9/10"},
            {"bytes=-100", "0123456789", "bytes 0-9/10"},
            {"Bytes = 0-0", "0", "bytes 0-0/10"}
          ] do
        conn = request_with(path(blob), [{"range", range}])

        assert conn.status == 206, range
        assert conn.resp_body == body
        assert header(conn, "content-range") == content_range
        assert header(conn, "content-length") == Integer.to_string(byte_size(body))
        assert header(conn, "content-type") == "application/pdf; charset=utf-8"
        assert header(conn, "accept-ranges") == "bytes"
      end
    end

    test "is not weighed for a HEAD, which gets the whole length", %{blob: blob} do
      etag = ~s("#{checksum("0123456789")}")

      for headers <- [
            [{"range", "bytes=2-5"}],
            [{"range", "bytes=20-"}],
            [{"range", "bytes=2-5"}, {"if-range", etag}]
          ] do
        conn = request_with(path(blob), headers, :head)

        assert conn.status == 200
        assert header(conn, "content-length") == "10"
        assert header(conn, "content-range") == nil
        assert header(conn, "etag") == etag
        assert header(conn, "accept-ranges") == "bytes"
      end

      assert request_with(path(blob), [{"if-none-match", etag}], :head).status == 304
      refute_received {:stream, _}
    end

    test "that cannot be satisfied gets 416", %{blob: blob} do
      for range <- ["bytes=10-", "bytes=10-20", "bytes=-0"] do
        conn = request_with(path(blob), [{"range", range}])

        assert conn.status == 416, range
        assert header(conn, "content-range") == "bytes */10"
        assert header(conn, "content-disposition") == nil
      end
    end

    test "of an empty file gets the whole file with 200" do
      empty = stored!("")

      for range <- ["bytes=-1", "bytes=0-", "bytes=0-0", "bytes=5-"] do
        conn = request_with(path(empty), [{"range", range}])

        assert conn.status == 200, range
        assert conn.resp_body == ""
        assert header(conn, "content-length") == "0"
        assert header(conn, "content-range") == nil
      end
    end

    test "several, or of another form, get the whole file with 200", %{blob: blob} do
      for range <- ["bytes=0-1,4-5", "bytes=5-2", "items=0-1", "bytes=a-b", "bytes=-", "bytes"] do
        conn = request_with(path(blob), [{"range", range}])

        assert conn.status == 200, range
        assert conn.resp_body == "0123456789"
        assert header(conn, "content-range") == nil
      end

      # two fields
      conn = conn(:get, path(blob))

      conn = %{
        conn
        | req_headers: [{"range", "bytes=0-1"}, {"range", "bytes=4-5"} | conn.req_headers]
      }

      assert Blobs.call(conn, Blobs.init(@opts)).status == 200
    end

    test "of a file that is empty where the row has a size gets 502, logged" do
      blob = stored!("", %{service_name: "empty_range", byte_size: 10})

      log =
        capture_log(fn ->
          conn = request_with(path(blob), [{"range", "bytes=0-3"}])
          assert conn.status == 502
          assert header(conn, "content-range") == nil
        end)

      assert log =~ "could not serve the blob #{inspect(blob.id)}"
      assert log =~ "its file is empty, and its byte_size is 10"
    end

    test "from a service without :range gets the whole file with 200" do
      blob = chunked!(["0123456789"], 10)
      conn = request_with(path(blob), [{"range", "bytes=2-5"}])

      assert conn.status == 200
      assert conn.resp_body == "0123456789"
      assert header(conn, "accept-ranges") == nil
    end

    test "with an `If-Range` that matches the entity tag gets the part, else the whole file",
         %{blob: blob} do
      etag = ~s("#{checksum("0123456789")}")

      assert request_with(path(blob), [{"range", "bytes=2-5"}, {"if-range", etag}]).status == 206

      for if_range <- [~s("other"), "W/" <> etag, "Tue, 15 Dec 2026 02:00:00 GMT"] do
        conn = request_with(path(blob), [{"range", "bytes=2-5"}, {"if-range", if_range}])
        assert conn.status == 200, if_range
        assert conn.resp_body == "0123456789"
      end

      without = stored!("0123456789")

      assert request_with(path(without), [{"range", "bytes=2-5"}, {"if-range", ~s("")}]).status ==
               200
    end
  end

  describe "the mount" do
    test "refuses an option it does not know" do
      for option <- [secret: "s", service: :test] do
        error = assert_raise ArgumentError, fn -> Blobs.init(@opts ++ [option]) end
        assert Exception.message(error) =~ "unknown options [#{inspect(elem(option, 0))}]"
      end
    end

    test "refuses an option given twice as given twice" do
      error =
        assert_raise ArgumentError, fn ->
          Blobs.init([inline: :none] ++ @opts ++ [inline: :images])
        end

      assert Exception.message(error) =~ "options given more than once: [:inline]"
      refute Exception.message(error) =~ "unknown"
    end

    test "refuses a missing blob resource, or a module that is not one" do
      assert_raise ArgumentError, ~r/`:blob_resource` is required/, fn -> Blobs.init([]) end

      for module <- [AshStorage.Test.Post, String, NoSuchModule] do
        assert_raise ArgumentError, ~r/is not a blob resource/, fn ->
          Blobs.init(blob_resource: module)
        end
      end
    end

    test "refuses a blob resource without a signing_secret" do
      assert_raise ArgumentError, ~r/has no signing_secret/, fn ->
        Blobs.init(blob_resource: NoSecret.Blob)
      end
    end

    test "refuses an `:inline` or `:max_lifetime_seconds` of the wrong form" do
      assert_raise ArgumentError, ~r/invalid :inline option/, fn ->
        Blobs.init(@opts ++ [inline: :everything])
      end

      for value <- [0, "60"] do
        assert_raise ArgumentError, ~r/invalid :max_lifetime_seconds option/, fn ->
          Blobs.init(@opts ++ [max_lifetime_seconds: value])
        end
      end
    end

    test "refuses a `:max_lifetime_seconds` below the blob resource's `app_url_lifetime`" do
      error =
        assert_raise ArgumentError, fn ->
          Blobs.init(blob_resource: TenMinutes.Blob, max_lifetime_seconds: 599)
        end

      assert Exception.message(error) =~ "`:max_lifetime_seconds` is 599"
      assert Exception.message(error) =~ "issues URLs for 600 seconds"
      assert Exception.message(error) =~ "`app_url_lifetime`"

      assert_raise ArgumentError, ~r/is 3599, .* for 3600 seconds/, fn ->
        Blobs.init(@opts ++ [max_lifetime_seconds: 3599])
      end

      at_the_limit = Blobs.init(blob_resource: TenMinutes.Blob, max_lifetime_seconds: 600)
      assert at_the_limit.max_lifetime_seconds == 600
      assert Blobs.init(blob_resource: TenMinutes.Blob).max_lifetime_seconds == nil
    end

    test "needs no base_url" do
      # AshStorage.Test.Blob declares none
      assert Blobs.init(blob_resource: AshStorage.Test.Blob).blob_resource == AshStorage.Test.Blob
    end
  end
end
