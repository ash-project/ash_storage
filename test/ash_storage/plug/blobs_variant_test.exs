defmodule AshStorage.Plug.BlobsVariantTest do
  # The variant route of `AshStorage.Plug.Blobs`: a token that names a
  # source blob, a host, an attachment and a variant, and each step from the
  # declaration to the variant's file
  use AshStorage.StorageCase, async: false

  require Ash.Query

  import AshStorage.Test.Helpers, only: [signing_secret: 0]
  import AshStorage.Test.PlugHelpers, only: [header: 2]
  import ExUnit.CaptureLog
  import Plug.Test

  alias AshStorage.Operations
  alias AshStorage.Pipeline.Scope
  alias AshStorage.Plug.Blobs
  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Token

  # Counts its runs in the test process, where the plug runs
  defmodule CountingVariant do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(content_type), do: AshStorage.Test.UppercaseVariant.accept?(content_type)

    @impl true
    def transform(source, dest, opts, info) do
      send(self(), :transformed)
      AshStorage.Test.UppercaseVariant.transform(source, dest, opts, info)
    end
  end

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.Plug.BlobsVariantTest.Post,
      base_url: "/blobs",
      app_url_lifetime: {10, :minute}
  end

  # A second blob resource with the same secret
  defmodule OtherStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources, attachment: false
  end

  defmodule TenantStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.Plug.BlobsVariantTest.TenantPost,
      base_url: "/blobs",
      multitenancy: :context
  end

  defmodule Post do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service :test
      serve_through :app
      attachment_resource AshStorage.Plug.BlobsVariantTest.Storage.Attachment

      has_one_attached :doc do
        variant :upper, AshStorage.Plug.BlobsVariantTest.CountingVariant, generate: :on_demand
        variant :broken, AshStorage.Test.FailingVariant, generate: :on_demand
        variant :eager, AshStorage.Test.UppercaseVariant, generate: :eager
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  defmodule TenantPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    multitenancy do
      strategy :context
    end

    storage do
      service :test
      serve_through :app
      attachment_resource AshStorage.Plug.BlobsVariantTest.TenantStorage.Attachment

      has_one_attached :doc do
        variant :upper, AshStorage.Test.UppercaseVariant, generate: :on_demand
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  @opts [blob_resource: Storage.Blob]

  defp attached!(content \\ "hello", content_type \\ "text/plain", opts \\ []) do
    {resource, opts} = Keyword.pop(opts, :resource, Post)
    post = Ash.create!(resource, %{}, opts)

    {:ok, %{blob: source}} =
      Operations.attach(
        post,
        :doc,
        content,
        [filename: "notes.txt", content_type: content_type] ++ opts
      )

    source
  end

  defp target(resource) do
    {:ok, target} = AshStorage.Pipeline.resolve(resource, :doc)
    target
  end

  defp variant_def(name, resource),
    do: Enum.find(target(resource).attachment.variants, &(&1.name == name))

  # The path below the mount of the variant route's URL, as the library
  # signs it
  defp path(source, variant, opts \\ []) do
    resource = Keyword.get(opts, :resource, Post)
    scope = %Scope{tenant: opts[:tenant]}

    {:ok, "/blobs" <> path} =
      AshStorage.Pipeline.BlobUrl.variant_url(
        source,
        scope,
        target(resource),
        variant_def(variant, resource)
      )

    path
  end

  # A token of the claims given, for a source of `Storage.Blob`
  defp token_path(source, claims) do
    claims = Map.merge(%{"b" => to_string(source.id), "m" => inspect(Storage.Blob)}, claims)
    "/" <> Token.sign(claims, signing_secret(), purpose: :serve_blob) <> "/v"
  end

  # Keeps the trace messages it gets until it is asked for them
  defp collect(messages) do
    receive do
      {:collected, to} -> send(to, {:collected, Enum.reverse(messages)})
      message -> collect([message | messages])
    end
  end

  defp request(path, opts \\ @opts, method \\ :get, headers \\ []) do
    conn =
      Enum.reduce(headers, conn(method, path), fn {k, v}, c ->
        Plug.Conn.put_req_header(c, k, v)
      end)

    Blobs.call(conn, Blobs.init(opts))
  end

  defp row(source, name, resource \\ Storage.Blob, opts \\ []) do
    resource
    |> Ash.Query.filter(variant_of_blob_id == ^source.id and variant_name == ^to_string(name))
    |> Ash.read_one!([action: :read_blobs, authorize?: false] ++ opts)
  end

  # A response that is not the file: kept by no cache, without a header of
  # the file, and without detail
  defp assert_refused(conn, status) do
    assert conn.status == status
    assert header(conn, "cache-control") == "no-store"

    for name <- ["content-disposition", "etag", "accept-ranges", "content-range"] do
      assert header(conn, name) == nil
    end

    refute conn.resp_body =~ "transform"
  end

  describe "a variant no call has generated" do
    test "is generated by the request and served" do
      source = attached!()

      conn = request(path(source, :upper))

      assert conn.status == 200
      assert conn.resp_body == "HELLO"
      assert_received :transformed

      variant = row(source, :upper)
      assert variant.variant_status == :ready
      assert header(conn, "content-length") == "5"
      assert header(conn, "etag") == ~s("#{variant.checksum}")
      assert header(conn, "content-disposition") =~ ~s(filename="upper_notes.txt")
      assert header(conn, "cache-control") == "private, no-cache"
    end

    test "of any `generate` mode is generated by the request" do
      source = attached!()
      variant = row(source, :eager)
      Ash.destroy!(variant, action: :destroy_blob, authorize?: false)

      conn = request(path(source, :eager))

      assert conn.status == 200
      assert conn.resp_body == "HELLO"
    end

    test "is generated by a HEAD, which gets the variant's length and does not read its file" do
      source = attached!()

      conn = request(path(source, :upper), @opts, :head)

      assert conn.status == 200
      assert header(conn, "content-length") == "5"
      variant = row(source, :upper)
      assert variant.variant_status == :ready

      # with the file gone a GET fails, and a HEAD is still answered
      :ok = Store.delete(variant.key, Context.new([]))
      assert request(path(source, :upper), @opts, :head).status == 200
      capture_log(fn -> assert request(path(source, :upper)).status == 404 end)
    end
  end

  describe "a ready variant" do
    setup do
      source = attached!()
      assert request(path(source, :upper)).status == 200
      assert_received :transformed
      %{source: source, variant: row(source, :upper)}
    end

    test "is served from its row, without generating it again", %{source: source} do
      conn = request(path(source, :upper))

      assert conn.status == 200
      assert conn.resp_body == "HELLO"
      refute_received :transformed
    end

    test "answers ranges and `If-None-Match` from its row", %{source: source, variant: variant} do
      conn = request(path(source, :upper), @opts, :get, [{"range", "bytes=1-2"}])
      assert conn.status == 206
      assert conn.resp_body == "EL"
      assert header(conn, "content-range") == "bytes 1-2/5"

      conn =
        request(path(source, :upper), @opts, :get, [
          {"if-none-match", ~s("#{variant.checksum}")}
        ])

      assert conn.status == 304
    end

    test "is a download when the URL asks for one", %{source: source} do
      claims = %{"r" => inspect(Post), "a" => "doc", "v" => "upper", "d" => "attachment"}
      conn = request(token_path(source, claims))

      assert conn.status == 200
      assert header(conn, "content-disposition") =~ "attachment"
    end
  end

  describe "a variant the route does not serve" do
    test "of a declaration that is gone gets 404, and makes no atom" do
      source = attached!()
      host = "Elixir.AshStorage.NoSuchHost#{System.unique_integer([:positive])}"

      for claims <- [
            %{"r" => host, "a" => "doc", "v" => "upper"},
            %{"r" => inspect(Post), "a" => "gone", "v" => "upper"},
            %{"r" => inspect(Post), "a" => "doc", "v" => "gone"}
          ] do
        assert_refused(request(token_path(source, claims)), 404)
      end

      assert_raise ArgumentError, fn -> String.to_existing_atom(host) end
      assert row(source, :upper) == nil
    end

    test "of a file the variant does not accept gets 404, and no row" do
      source = attached!("png", "image/png")

      assert_refused(request(path(source, :upper)), 404)
      assert row(source, :upper) == nil
    end

    test "that failed and is not due again gets 404" do
      source = attached!()
      assert_refused(capture(fn -> request(path(source, :broken)) end), 500)
      assert row(source, :broken).variant_status == :failed

      assert_refused(request(path(source, :broken)), 404)
    end

    test "that is not applicable gets 404" do
      source = attached!()
      assert request(path(source, :upper)).status == 200
      Ash.Seed.update!(row(source, :upper), %{variant_status: :not_applicable})

      assert_refused(request(path(source, :upper)), 404)
    end

    test "that failed and is due again is generated" do
      source = attached!()
      assert request(path(source, :upper)).status == 200

      row(source, :upper)
      |> Ash.Seed.update!(%{
        variant_status: :failed,
        state: :pending,
        ash_storage: %{"v" => 1, "variant" => %{"error" => "earlier"}}
      })
      |> Ash.Seed.update!(%{updated_at: DateTime.add(DateTime.utc_now(), -1, :day)})

      conn = request(path(source, :upper))

      assert conn.status == 200
      assert conn.resp_body == "HELLO"
      assert row(source, :upper).variant_status == :ready
    end

    test "that another call holds gets 503 with `Retry-After` when the wait ends" do
      source = attached!()
      assert request(path(source, :upper)).status == 200

      Ash.Seed.update!(row(source, :upper), %{
        variant_status: :processing,
        state: :pending,
        ash_storage: %{"v" => 1, "variant" => %{"claim" => "another call"}},
        updated_at: DateTime.utc_now()
      })

      # the test's calls to `Process.sleep/1` are traced while it requests:
      # a wait of 0 takes none
      collector = spawn_link(fn -> collect([]) end)
      :erlang.trace_pattern({Process, :sleep, 1}, true, [:local])
      on_exit(fn -> :erlang.trace_pattern({Process, :sleep, 1}, false, [:local]) end)
      :erlang.trace(self(), true, [:call, {:tracer, collector}])
      conn = request(path(source, :upper), @opts ++ [variant_wait_seconds: 0])
      :erlang.trace(self(), false, [:call])

      ref = :erlang.trace_delivered(self())
      assert_receive {:trace_delivered, _, ^ref}
      send(collector, {:collected, self()})
      assert_receive {:collected, []}

      assert_refused(conn, 503)
      assert header(conn, "retry-after") == "5"
    end

    test "of a source that is itself a variant gets 404, and no row" do
      source = attached!()
      assert request(path(source, :upper)).status == 200
      variant = row(source, :upper)

      claims = %{"b" => to_string(variant.id), "r" => inspect(Post), "a" => "doc", "v" => "upper"}
      assert_refused(request(token_path(source, claims)), 404)
      assert row(variant, :upper) == nil
    end

    test "of a source whose service cannot be resolved gets 502, logged, and no row" do
      source = attached!()
      Ash.Seed.update!(source, %{service_name: "removed"})

      log = capture_log(fn -> assert_refused(request(path(source, :upper)), 502) end)

      assert log =~ "AshStorage.Plug.Blobs could not serve the blob #{inspect(source.id)}"
      assert log =~ "its service cannot be resolved"
      assert row(source, :upper) == nil
    end

    test "of a source whose service has no file for it gets 404, logged" do
      source = attached!()
      :ok = AshStorage.Service.Test.delete(source.key, AshStorage.Service.Context.new([]))

      log = capture_log(fn -> assert_refused(request(path(source, :upper)), 404) end)

      assert log =~ "its service has no file for it"
      assert row(source, :upper).variant_status == :failed
      assert_refused(request(path(source, :upper)), 404)
    end

    test "whose generation fails gets 500; the detail goes to the log" do
      source = attached!()

      log =
        capture_log(fn ->
          assert_refused(request(path(source, :broken)), 500)
        end)

      assert log =~ "AshStorage.Plug.Blobs could not serve the blob #{inspect(source.id)}"
      assert log =~ ~s(its variant "broken" could not be generated: :transform_failed)
      assert row(source, :broken).variant_status == :failed
    end
  end

  describe "a token for a variant" do
    test "with only some of `r`, `a` and `v`, or one that is not a string, gets 403" do
      source = attached!()
      all = %{"r" => inspect(Post), "a" => "doc", "v" => "upper"}

      for drop <- [["r"], ["a"], ["v"], ["r", "a"], ["a", "v"]] do
        assert_refused(request(token_path(source, Map.drop(all, drop))), 403)
      end

      assert_refused(request(token_path(source, %{all | "v" => 1})), 403)
      assert row(source, :upper) == nil
    end

    test "of another blob resource gets 403" do
      source = attached!()
      claims = %{"r" => inspect(Post), "a" => "doc", "v" => "upper"}

      conn = request(token_path(source, Map.put(claims, "m", inspect(OtherStorage.Blob))))

      assert_refused(conn, 403)
      assert row(source, :upper) == nil
    end

    test "lives the blob resource's `app_url_lifetime`" do
      source = attached!()
      [token, "upper"] = source |> path(:upper) |> String.split("/", trim: true)

      assert {:ok, claims} = Token.verify(token, signing_secret(), purpose: :serve_blob)
      assert claims["e"] - claims["i"] == 600

      assert Map.take(claims, ["r", "a", "v"]) == %{
               "r" => inspect(Post),
               "a" => "doc",
               "v" => "upper"
             }
    end

    test "is served in its tenant, and generates the variant there" do
      source = attached!("hello", "text/plain", resource: TenantPost, tenant: "org_a")
      opts = [blob_resource: TenantStorage.Blob]

      conn = request(path(source, :upper, resource: TenantPost, tenant: "org_a"), opts)

      assert conn.status == 200
      assert conn.resp_body == "HELLO"

      assert row(source, :upper, TenantStorage.Blob, tenant: "org_a").variant_status == :ready
      assert row(source, :upper, TenantStorage.Blob, tenant: "org_b") == nil

      assert_refused(
        request(path(source, :upper, resource: TenantPost, tenant: "org_b"), opts),
        404
      )
    end
  end

  describe "the mount" do
    test "takes `:variant_wait_seconds`, a non-negative integer" do
      assert %{variant_wait_ms: 0} = Blobs.init(@opts ++ [variant_wait_seconds: 0])
      assert %{variant_wait_ms: 15_000} = Blobs.init(@opts)

      for value <- [-1, 1.5, "15", nil] do
        assert_raise ArgumentError, ~r/invalid `:variant_wait_seconds`/, fn ->
          Blobs.init(@opts ++ [variant_wait_seconds: value])
        end
      end
    end
  end

  defp capture(fun) do
    {conn, _log} = with_log(fun)
    conn
  end
end
