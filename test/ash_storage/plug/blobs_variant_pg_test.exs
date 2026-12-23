defmodule AshStorage.Plug.BlobsVariantPgTest do
  # The variant route of `AshStorage.Plug.Blobs` and a request whose process
  # dies while it generates the variant. The requests need real commits, so
  # each runs on a separate connection, outside the sandbox, and the rows
  # are deleted afterwards.
  use AshStorage.RepoCase, async: false

  require Ash.Query

  import Plug.Test

  alias AshStorage.Operations
  alias AshStorage.Pipeline.Scope
  alias AshStorage.Plug.Blobs
  alias AshStorage.Service.Test, as: Store
  alias Ecto.Adapters.SQL.Sandbox

  use AshStorage.Test.StorageResources,
    data_layer: :postgres,
    host: AshStorage.Plug.BlobsVariantPgTest.Post,
    base_url: "/blobs"

  # Tells the test it runs and waits for `:go`, when the test asks for it
  defmodule HeldVariant do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(content_type), do: AshStorage.Test.UppercaseVariant.accept?(content_type)

    @impl true
    def transform(source, dest, opts) do
      case :persistent_term.get({__MODULE__, :test}, nil) do
        nil ->
          :ok

        test ->
          send(test, {:transforming, self()})

          receive do
            :go -> :ok
          end
      end

      AshStorage.Test.UppercaseVariant.transform(source, dest, opts)
    end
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
      service(:test)
      serve_through(:app)
      blob_resource(AshStorage.Plug.BlobsVariantPgTest.Blob)
      attachment_resource(AshStorage.Plug.BlobsVariantPgTest.Attachment)

      has_one_attached :doc do
        variant(:upper, AshStorage.Plug.BlobsVariantPgTest.HeldVariant)
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]
    end
  end

  alias __MODULE__.Blob

  defp unboxed(fun), do: Sandbox.unboxed_run(TestRepo, fun)

  setup do
    {post, source} =
      unboxed(fn ->
        post = Ash.create!(Post, %{title: "variant route"})

        {:ok, %{blob: source}} =
          Operations.attach(post, :doc, "hello", filename: "n.txt", content_type: "text/plain")

        {post, source}
      end)

    on_exit(fn ->
      :persistent_term.erase({HeldVariant, :test})

      unboxed(fn ->
        TestRepo.query!("DELETE FROM storage_attachments WHERE post_id = $1", [
          Ecto.UUID.dump!(post.id)
        ])

        TestRepo.query!("DELETE FROM posts WHERE id = $1", [Ecto.UUID.dump!(post.id)])
        AshStorage.Test.Helpers.delete_variant_rows!(TestRepo, source.id)

        TestRepo.query!("DELETE FROM storage_blobs WHERE id = $1", [
          Ecto.UUID.dump!(source.id)
        ])
      end)

      Store.reset!()
    end)

    %{post: post, source: source}
  end

  defp path(source) do
    {:ok, target} = AshStorage.Pipeline.resolve(Post, :doc)
    [variant_def] = target.attachment.variants

    {:ok, "/blobs" <> path} =
      AshStorage.Pipeline.BlobUrl.variant_url(source, %Scope{}, target, variant_def)

    path
  end

  defp row(source) do
    unboxed(fn ->
      Blob
      |> Ash.Query.filter(variant_of_blob_id == ^source.id and variant_name == "upper")
      |> Ash.read_one!(action: :read_blobs, authorize?: false)
    end)
  end

  # The claim's watcher: the process the generator spawned
  defp watcher_of(pid) do
    assert_receive {:trace, ^pid, :spawn, spawned, {:erlang, :apply, [fun, []]}}, 5_000

    case Function.info(fun, :module) do
      {:module, AshStorage.VariantGenerator} -> spawned
      _ -> watcher_of(pid)
    end
  end

  # The process of a request is killed, as Bandit kills it when an HTTP/2
  # client closes its connection. The test checks its sandbox connection in,
  # so that the claim's watcher writes on a connection of the pool, as the
  # requests do
  test "a request whose process dies during the transform leaves the variant to the next request",
       %{source: source} do
    Sandbox.checkin(TestRepo)
    Sandbox.mode(TestRepo, :auto)
    on_exit(fn -> Sandbox.mode(TestRepo, :manual) end)

    :persistent_term.put({HeldVariant, :test}, self())
    path = path(source)

    pid =
      spawn(fn ->
        receive do: (:start -> :ok)
        unboxed(fn -> Blobs.call(conn(:get, path), Blobs.init(blob_resource: Blob)) end)
      end)

    # the request's spawns, from its start
    :erlang.trace(pid, true, [:procs])
    send(pid, :start)
    watcher = watcher_of(pid)

    assert_receive {:transforming, ^pid}, 5_000
    ref = Process.monitor(watcher)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^watcher, :normal}, 5_000
    assert row(source).variant_status == :pending

    :persistent_term.erase({HeldVariant, :test})
    conn = unboxed(fn -> Blobs.call(conn(:get, path), Blobs.init(blob_resource: Blob)) end)

    assert conn.status == 200
    assert conn.resp_body == "HELLO"
    assert row(source).variant_status == :ready
  end
end
