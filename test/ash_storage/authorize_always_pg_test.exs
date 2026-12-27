defmodule AshStorage.AuthorizeAlwaysPgTest do
  # The library in a domain with `authorize :always`, where Ash refuses
  # `authorize?: false`
  use AshStorage.RepoCase, async: false

  import AshStorage.Test.Helpers, only: [drain: 2]

  alias AshStorage.Operations
  alias AshStorage.Plug.Blobs
  alias AshStorage.Service.Test, as: Store

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    authorization do
      authorize :always
    end

    resources do
      allow_unregistered? true
    end
  end

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      domain: AshStorage.AuthorizeAlwaysPgTest.Domain,
      host: AshStorage.AuthorizeAlwaysPgTest.Post,
      policies: :through_host,
      attachments: [:cover_image, :documents, :report, :fragile],
      base_url: "/blobs",
      oban: [triggers: [:purge_blob, :generate_variant, :run_pending_analyzers]]
  end

  defmodule Post do
    @moduledoc false
    use AshStorage.Test.PgPostResource,
      domain: AshStorage.AuthorizeAlwaysPgTest.Domain,
      storage:
        {AshStorage.AuthorizeAlwaysPgTest.Storage.Blob,
         AshStorage.AuthorizeAlwaysPgTest.Storage.Attachment}
  end

  alias __MODULE__.{Post, Storage}

  setup do
    %{post: Ash.create!(Post, %{title: "always"})}
  end

  defp attach(post, name, content) do
    Operations.attach(post, name, content, filename: "f.txt", content_type: "text/plain")
  end

  # The content of every stored file, once the purge jobs have run
  defp stored do
    assert %{failure: 0} = drain(Storage.Blob, :purge_blob)
    Store.list_keys() |> Enum.map(&elem(Store.download(&1, []), 1)) |> Enum.sort()
  end

  test "attaches, replaces and purges a file with its eager variant", %{post: post} do
    assert {:ok, _} = attach(post, :fragile, "old")
    assert stored() == ["OLD", "old", "old"]

    assert {:ok, _} = attach(post, :fragile, "new")
    assert stored() == ["NEW", "new", "new"]

    assert {:ok, _} = Operations.purge(post, :fragile)
    assert stored() == []
  end

  test "deletes the files of an attach that fails in the caller's transaction", %{post: post} do
    assert {:error, _} = TestRepo.transaction(fn -> attach(post, :fragile, "FAIL") end)
    assert stored() == []
  end

  test "sweeps a blob that nothing references", %{post: post} do
    assert {:ok, %{blob: blob}} = attach(post, :fragile, "old")
    assert {:ok, _} = Operations.detach(post, :fragile)
    Ash.Seed.update!(blob, %{updated_at: ~U[2020-01-01 00:00:00.000000Z]})

    assert {:ok, _} = Operations.sweep(Storage.Blob)
    assert stored() == []
  end

  test "generates a variant in a job, and serves it", %{post: post} do
    assert {:ok, %{blob: blob}} = attach(post, :cover_image, "hello")
    assert %{success: 1, failure: 0} = drain(Storage.Blob, :generate_variant)
    assert stored() == ["HELLO", "HELLO", "hello"]

    assert {:ok, "/blobs" <> path} = Operations.blob_url(blob, serve_through: :app)
    conn = Blobs.call(Plug.Test.conn(:get, path), Blobs.init(blob_resource: Storage.Blob))
    assert {conn.status, conn.resp_body} == {200, "hello"}
  end

  # Ash before 3.39.2 reloads the row an update wrote without the private
  # context of the update
  @tag skip: Version.compare(to_string(Application.spec(:ash, :vsn)), "3.39.2") == :lt
  test "generates a variant on demand", %{post: post} do
    assert {:ok, _} = attach(post, :cover_image, "hello")

    assert {:ok, %{variant_status: :ready}} =
             Operations.ensure_variant(post, :cover_image, :oban_upper)

    assert stored() == ["HELLO", "HELLO", "hello"]
  end

  test "still refuses a caller that skips authorization" do
    assert_raise Ash.Error.Forbidden.DomainRequiresAuthorization, fn ->
      Operations.sweep(Storage.Blob, authorize?: false)
    end
  end
end
