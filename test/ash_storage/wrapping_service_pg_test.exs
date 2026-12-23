defmodule AshStorage.WrappingServicePgTest do
  # A service that wraps another one and keeps a secret for each file in its
  # state, through every path of the library: attach, download, variants,
  # analyzers, Plug.Blobs, direct uploads, replace, purge, sweep and prune,
  # and nested with Mirrors
  use AshStorage.RepoCase, async: false

  import AshStorage.Test.Helpers, only: [drain: 2, update_with_blob: 3]
  import ExUnit.CaptureLog
  import Plug.Test

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Pipeline.State
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.WrappingService

  @plain "a file to be wrapped, in plain text"
  @plain_store :wrapping_pg_plain
  @keys %{"k1" => "0123456789abcdef", "k2" => "fedcba9876543210"}
  @copy_store :wrapping_pg_copy

  defmodule Peek do
    @moduledoc false
    # Records the size and the first bytes of the file it is given
    @behaviour AshStorage.Analyzer

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def analyze(path, _opts) do
      data = File.read!(path)

      {:ok,
       %{"size" => byte_size(data), "start" => binary_part(data, 0, min(6, byte_size(data)))}}
    end
  end

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.WrappingServicePgTest.Post,
      base_url: "/blobs",
      services: [
        plain: {AshStorage.Service.Test, name: :wrapping_pg_plain},
        copy: {AshStorage.Service.Test, name: :wrapping_pg_copy},
        wrapped:
          {AshStorage.Test.WrappingService,
           inner: :plain, keys: %{"k1" => "0123456789abcdef", "k2" => "fedcba9876543210"}},
        mirror: {AshStorage.Service.Mirror, primary: :plain, mirrors: [:copy]},
        over_mirror: {AshStorage.Test.WrappingService, inner: :mirror},
        wrapped_copy: {AshStorage.Test.WrappingService, inner: :copy},
        under_mirror: {AshStorage.Service.Mirror, primary: :wrapped, mirrors: [:wrapped_copy]},
        over_wrapped: {AshStorage.Test.WrappingService, inner: :wrapped}
      ],
      oban: [
        triggers: [:purge_blob, :generate_variant, :run_pending_analyzers],
        max_attempts: 1
      ]
  end

  defmodule Post do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage]

    postgres do
      table "posts"
      repo(AshStorage.TestRepo)
    end

    storage do
      service(:wrapped)
      serve_through(:app)
      blob_resource(AshStorage.WrappingServicePgTest.Storage.Blob)
      attachment_resource(AshStorage.WrappingServicePgTest.Storage.Attachment)

      has_one_attached :doc do
        analyzer(:peek, AshStorage.WrappingServicePgTest.Peek, analyze: :eager)
        analyzer(:later_peek, AshStorage.WrappingServicePgTest.Peek, analyze: :oban)
        variant(:eager, AshStorage.Test.UppercaseVariant, generate: :eager)
        variant(:later, {AshStorage.Test.UppercaseVariant, suffix: "!"}, generate: :oban)
        variant(:on_request, {AshStorage.Test.UppercaseVariant, suffix: "?"})
      end

      has_one_attached(:bare)
      has_one_attached(:over_mirror, service: :over_mirror)
      has_one_attached(:under_mirror, service: :under_mirror)
      has_one_attached(:over_wrapped, service: :over_wrapped)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]

      update :update_doc_blob do
        require_atomic? false
        argument :doc_blob_id, :string
        change attach_blob(:doc, argument: :doc_blob_id)
      end
    end
  end

  alias __MODULE__.Storage.Blob

  setup do
    for store <- [@plain_store, @copy_store], do: Store.reset!(name: store)
    :ok
  end

  defp post, do: Ash.create!(Post, %{title: "wrapped"})

  defp attach(post, name \\ :doc, data \\ @plain),
    do: Operations.attach(post, name, data, filename: "file.txt", content_type: "text/plain")

  defp reread(blob), do: Ash.get!(Blob, blob.id, action: :read_blobs, authorize?: false)

  defp variants(blob) do
    Blob
    |> Ash.Query.filter(variant_of_blob_id == ^blob.id)
    |> Ash.read!(action: :read_blobs, authorize?: false)
    |> Map.new(&{&1.variant_name, &1})
  end

  # The keys of a blob and of its variants
  defp keys(blob), do: [blob.key | blob |> variants() |> Map.values() |> Enum.map(& &1.key)]

  defp stored(key, store \\ @plain_store) do
    {:ok, data} = Store.download(key, name: store)
    data
  end

  defp stored?(key, store \\ @plain_store), do: Store.exists?(key, name: store)

  defp request(url, headers \\ [], method \\ :get, opts \\ []) do
    "/blobs" <> path = url

    conn =
      Enum.reduce(headers, conn(method, path), fn {k, v}, c ->
        Plug.Conn.put_req_header(c, k, v)
      end)

    AshStorage.Plug.Blobs.call(conn, AshStorage.Plug.Blobs.init([blob_resource: Blob] ++ opts))
  end

  defp header(conn, name), do: conn |> Plug.Conn.get_resp_header(name) |> List.first()

  defp url(post, name) do
    url = :"#{name}_url"
    post |> Ash.load!(url) |> Map.fetch!(url)
  end

  test "an attach stores opaque bytes and a row about the plaintext" do
    {:ok, %{blob: blob}} = attach(post())
    blob = reread(blob)

    assert blob.byte_size == byte_size(@plain)
    assert blob.checksum == "sha256:" <> (:sha256 |> :crypto.hash(@plain) |> Base.encode64())
    assert blob.content_type == "text/plain"
    assert %{"key_id" => "k1", "pad" => _} = State.service(blob)

    data = stored(blob.key)
    assert String.starts_with?(data, WrappingService.header())
    refute data =~ "plain text"
    assert byte_size(data) == byte_size(WrappingService.header()) + byte_size(@plain)
  end

  test "a download and a range give the plaintext" do
    {:ok, %{blob: blob}} = attach(post())
    blob = reread(blob)

    assert Operations.download(blob) == {:ok, @plain}
    assert {:ok, chunks} = Operations.stream_download(blob, range: {2, 5})
    assert Enum.join(chunks) == "file"
  end

  test "eager and oban variants are stored through the wrapper, each with a state" do
    {:ok, %{blob: blob}} = attach(post())
    assert %{success: 1} = drain(Blob, :generate_variant)

    variants = variants(blob)
    assert Map.keys(variants) |> Enum.sort() == ["eager", "later"]

    for {name, expected} <- [
          {"eager", String.upcase(@plain)},
          {"later", String.upcase(@plain) <> "!"}
        ] do
      variant = variants[name]

      assert variant.service_name == "wrapped"
      assert %{"pad" => pad} = State.service(variant)
      refute pad == State.service(reread(blob))["pad"]
      assert String.starts_with?(stored(variant.key), WrappingService.header())
      assert Operations.download(variant) == {:ok, expected}
    end
  end

  test "analyzers see the plaintext" do
    {:ok, %{blob: blob}} = attach(post())
    assert %{success: 1} = drain(Blob, :run_pending_analyzers)

    expected = %{"size" => byte_size(@plain), "start" => binary_part(@plain, 0, 6)}
    assert reread(blob).analysis == %{"peek" => expected, "later_peek" => expected}
  end

  test "`Plug.Blobs` answers `GET`, `HEAD` and a range" do
    post = post()
    {:ok, _} = attach(post)
    url = url(post, :doc)

    conn = request(url)
    assert conn.status == 200
    assert conn.resp_body == @plain
    assert header(conn, "etag") != nil
    assert header(conn, "accept-ranges") == "bytes"

    conn = request(url, [], :head)
    assert conn.status == 200
    assert conn.resp_body == ""
    assert header(conn, "content-length") == "#{byte_size(@plain)}"

    conn = request(url, [{"range", "bytes=2-5"}])
    assert conn.status == 206
    assert conn.resp_body == "file"
    assert header(conn, "content-range") == "bytes 2-5/#{byte_size(@plain)}"
  end

  test "a variant is generated on the first request, through the wrapper" do
    post = post()
    {:ok, %{blob: blob}} = attach(post)
    refute Map.has_key?(variants(blob), "on_request")

    conn = request(url(post, :doc_on_request))
    assert conn.status == 200
    assert conn.resp_body == String.upcase(@plain) <> "?"

    variant = variants(blob)["on_request"]
    assert variant.service_name == "wrapped"
    assert %{"pad" => _} = State.service(variant)
    assert String.starts_with?(stored(variant.key), WrappingService.header())
    refute stored(variant.key) =~ "PLAIN TEXT"

    # the second request reads what the first one stored
    conn = request(url(post, :doc_on_request), [{"range", "bytes=2-5"}])
    assert conn.status == 206
    assert conn.resp_body == "FILE"
  end

  test "a mount that redirects the wrapper's blobs answers `502`" do
    post = post()
    {:ok, %{blob: blob}} = attach(post)

    {conn, log} =
      with_log(fn -> request(url(post, :doc), [], :get, redirect: [:wrapped]) end)

    # the wrapper grants no :url, so there is nothing to redirect to, and
    # no byte of the file is sent
    assert conn.status == 502
    refute conn.resp_body =~ @plain
    assert log =~ inspect(blob.id)
    assert log =~ "redirected to its service :wrapped, which does not grant :url"
    refute log =~ "0123456789abcdef"
  end

  test "a direct upload is refused and leaves no row" do
    assert {:error, %AshStorage.Error.Unsupported{capability: :direct_upload}} =
             Operations.prepare_direct_upload(Post, :doc,
               filename: "file.txt",
               content_type: "text/plain",
               byte_size: 3
             )

    assert Ash.read!(Blob, action: :read_blobs, authorize?: false) == []
  end

  test "a replace, a purge and a sweep leave no file" do
    post = post()
    {:ok, %{blob: first}} = attach(post)
    drain(Blob, :generate_variant)
    first_keys = keys(first)
    assert length(first_keys) == 3

    {:ok, %{blob: second}} = attach(post, :doc, "the second file")
    drain(Blob, :purge_blob)
    refute Enum.any?(first_keys, &stored?/1)
    assert Operations.download(reread(second)) == {:ok, "the second file"}

    drain(Blob, :generate_variant)
    second_keys = keys(second)
    assert length(second_keys) == 3
    {:ok, _} = Operations.purge(post, :doc)
    drain(Blob, :purge_blob)
    refute Enum.any?(second_keys, &stored?/1)

    {:ok, %{blob: third}} = attach(post, :doc, "the third file")
    {:ok, _} = Operations.detach(post, :doc)
    Ash.Seed.update!(reread(third), %{updated_at: DateTime.add(DateTime.utc_now(), -30, :day)})
    assert {:ok, %{marked: 1}} = Operations.sweep(Blob)
    drain(Blob, :purge_blob)
    refute stored?(third.key)
    assert Store.list_keys(name: @plain_store) == []
  end

  test "a prune removes a stale variant and its file" do
    post = post()
    {:ok, %{blob: blob}} = attach(post)
    %{"eager" => eager} = variants(blob)
    assert stored?(eager.key)

    # a variant made by an older definition of :eager
    Ash.Seed.update!(eager, %{variant_digest: "v1:older"})

    assert {:ok, %{stale: 1}} = Operations.prune_variants(Blob)
    assert %{success: 1} = drain(Blob, :purge_blob)

    refute Map.has_key?(variants(blob), "eager")
    refute stored?(eager.key)
    assert Operations.download(reread(blob)) == {:ok, @plain}
  end

  test "a blob attached by its signed id reads the same" do
    {:ok, %{blob: blob}} = attach(post())

    assert {:ok, post} = update_with_blob(post(), :doc, blob)
    assert Operations.download(Ash.load!(post, doc: :blob).doc.blob) == {:ok, @plain}
  end

  test "an eager analyzer on a stored blob, attached by its signed id, sees the plaintext" do
    {:ok, %{blob: blob}} = attach(post(), :bare)
    assert reread(blob).analysis == %{}

    assert {:ok, _post} = update_with_blob(post(), :doc, blob)

    assert reread(blob).analysis["peek"] == %{
             "size" => byte_size(@plain),
             "start" => binary_part(@plain, 0, 6)
           }
  end

  test "without its state a download is an error and a request a `502`" do
    post = post()
    {:ok, %{blob: blob}} = attach(post)
    Ash.Seed.update!(reread(blob), %{ash_storage: %{"v" => 1}})

    assert {:error, %AshStorage.Error.Invalid{reason: :no_key}} =
             Operations.download(reread(blob))

    {conn, log} = with_log(fn -> request(url(post, :doc)) end)
    assert conn.status == 502
    assert log =~ blob.key
    refute log =~ "0123456789abcdef"
  end

  describe "a key rotation" do
    # Reads `blob` as the wrapper would with only the keys given
    defp read_with(blob, keys) do
      ctx =
        AshStorage.Service.Context.new([inner: :plain, keys: keys],
          service: :wrapped,
          blob_resource: Blob,
          blob: blob,
          state: State.service(blob)
        )

      with {:ok, chunks} <- WrappingService.stream(blob.key, ctx, []),
           do: {:ok, Enum.join(chunks)}
    end

    defp rotate(blob) do
      {:ok, blob} =
        AshStorage.BlobState.update_service(blob, &WrappingService.rekey(&1, @keys, "k2"))

      blob
    end

    test "a key is rotated, and the old one is no longer needed" do
      {:ok, %{blob: blob}} = attach(post())
      only_new = Map.take(@keys, ["k2"])

      assert {:error, %AshStorage.Error.Invalid{reason: :no_key}} =
               read_with(reread(blob), only_new)

      blob = rotate(blob)

      assert %{"key_id" => "k2"} = State.service(reread(blob))
      assert read_with(reread(blob), only_new) == {:ok, @plain}
      assert Operations.download(reread(blob)) == {:ok, @plain}

      assert {:error, %AshStorage.Error.Invalid{reason: :no_key}} =
               read_with(reread(blob), Map.take(@keys, ["k1"]))
    end

    test "a rotation reaches the variants" do
      {:ok, %{blob: blob}} = attach(post())
      drain(Blob, :generate_variant)
      variants = variants(blob)
      assert map_size(variants) == 2

      for variant <- Map.values(variants), do: rotate(variant)

      for {name, variant} <- variants(blob) do
        assert %{"key_id" => "k2"} = State.service(variant)

        assert {:ok, data} = read_with(variant, Map.take(@keys, ["k2"]))
        assert data =~ String.upcase(@plain), name
      end

      # The source keeps its key until it is rotated itself
      assert %{"key_id" => "k1"} = State.service(reread(blob))
    end
  end

  describe "nested" do
    test "over a Mirror, under a Mirror and over another wrapper" do
      post = post()

      # One stored copy, mirrored: the same bytes in both stores
      {:ok, %{blob: blob}} = attach(post, :over_mirror)
      blob = reread(blob)
      assert stored(blob.key) == stored(blob.key, @copy_store)
      assert String.starts_with?(stored(blob.key), WrappingService.header())
      assert Operations.download(blob) == {:ok, @plain}

      # A wrapper for each mirror: two pads, two different stored copies
      {:ok, %{blob: blob}} = attach(post, :under_mirror)
      blob = reread(blob)

      assert %{"wrapped" => %{"pad" => one}, "wrapped_copy" => %{"pad" => two}} =
               State.service(blob)

      refute one == two
      refute stored(blob.key) == stored(blob.key, @copy_store)
      assert Operations.download(blob) == {:ok, @plain}

      # Wrapped twice: two headers
      {:ok, %{blob: blob}} = attach(post, :over_wrapped)
      blob = reread(blob)
      assert %{"pad" => _, "inner" => %{"pad" => _}} = State.service(blob)
      header = WrappingService.header()
      assert binary_part(stored(blob.key), 0, byte_size(header)) == header
      assert Operations.download(blob) == {:ok, @plain}

      for name <- [:over_mirror, :under_mirror, :over_wrapped] do
        {:ok, _} = Operations.purge(post, name)
      end

      drain(Blob, :purge_blob)
      assert Store.list_keys(name: @plain_store) == []
      assert Store.list_keys(name: @copy_store) == []
    end

    test "a lost primary copy is read from the mirror" do
      post = post()

      for name <- [:over_mirror, :under_mirror] do
        {:ok, %{blob: blob}} = attach(post, name)
        blob = reread(blob)
        :ok = Store.delete(blob.key, AshStorage.Service.Context.new(name: @plain_store))

        assert Operations.download(blob) == {:ok, @plain}

        conn = request(url(post, name), [{"range", "bytes=2-5"}])
        assert conn.status == 206
        assert conn.resp_body == "file"
      end
    end
  end
end
