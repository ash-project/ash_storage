defmodule AshStorage.OperationsScopeTest do
  use AshStorage.StorageCase, async: false

  alias AshStorage.Operations
  alias AshStorage.Test.ContextCapturingService, as: Capture

  # The matrix host under context multitenancy, on a service that records the
  # context of each call. The tests rely on its `:doc` attachment (one file)
  # and `:files` attachment (several), and on `:doc` having an analyzer.
  defmodule Resources do
    @moduledoc false
    use AshStorage.Test.MatrixResources,
      domain: AshStorage.Test.OpenDomain,
      multitenancy: :context,
      service: :capturing,
      services: [capturing: {AshStorage.Test.ContextCapturingService, []}]
  end

  alias __MODULE__.Resources.{Blob, Post}

  @actor %{id: "scoped-user"}

  setup do
    tenant = Ash.UUID.generate()

    scopes = [
      struct: %AshStorage.Test.Scope{current_user: @actor, current_tenant: tenant},
      map: %{actor: @actor, tenant: tenant}
    ]

    %{tenant: tenant, scopes: scopes, post: Ash.create!(Post, %{slug: "scoped"}, tenant: tenant)}
  end

  defp attached!(post, name, content, scope) do
    {:ok, %{blob: blob}} = Operations.attach(post, name, content, filename: content, scope: scope)
    blob
  end

  defp seen?(ctx, tenant), do: ctx.actor == @actor and ctx.tenant == tenant

  for kind <- [:struct, :map] do
    describe "with a #{kind} scope" do
      @kind kind

      test "prepare_direct_upload/3", %{scopes: scopes, tenant: tenant} do
        assert {:ok, upload} =
                 Operations.prepare_direct_upload(Post, :doc,
                   filename: "a.txt",
                   byte_size: 5,
                   scope: scopes[@kind]
                 )

        blob = AshStorage.Test.Helpers.prepared_blob!(upload, Blob, tenant: tenant)

        assert seen?(Capture.captured_direct_upload_context(blob.key), tenant)
        assert {:ok, _} = Ash.get(Blob, blob.id, tenant: tenant)
      end

      test "attach/4", %{scopes: scopes, tenant: tenant, post: post} do
        assert {:ok, %{blob: blob}} =
                 Operations.attach(post, :doc, "a", filename: "a.txt", scope: scopes[@kind])

        assert seen?(Capture.captured_context(blob.key), tenant)
      end

      test "detach/3, detach_all/3 and purge/3", %{
        scopes: scopes,
        tenant: tenant,
        post: post
      } do
        scope = scopes[@kind]
        [one, two, three] = for n <- ["1", "2", "3"], do: attached!(post, :files, n, scope)
        doc = attached!(post, :doc, "d", scope)

        attached = fn name ->
          post |> Ash.load!(name, tenant: tenant) |> Map.fetch!(name) |> List.wrap()
        end

        assert {:ok, [_]} = Operations.detach(post, :files, blob_id: one.id, scope: scope)

        assert Enum.sort(Enum.map(attached.(:files), & &1.blob_id)) ==
                 Enum.sort([two.id, three.id])

        assert {:ok, [_, _]} = Operations.detach_all(post, :files, scope: scope)
        assert attached.(:files) == []

        for blob <- [one, two, three],
            do: assert({:ok, %{state: :stored}} = Ash.get(Blob, blob.id, tenant: tenant))

        assert {:ok, [_]} = Operations.purge(post, :doc, scope: scope)
        assert attached.(:doc) == []
        assert {:error, _} = Ash.get(Blob, doc.id, tenant: tenant)
      end

      test "download/2 and stream_download/2", %{scopes: scopes, tenant: tenant, post: post} do
        {:ok, %{blob: blob}} =
          Operations.attach(post, :doc, "bytes", filename: "b.txt", tenant: tenant)

        assert {:ok, "bytes"} = Operations.download(blob, scope: scopes[@kind])
        assert seen?(Capture.captured_download_context(blob.key), tenant)

        Process.delete({Capture, :download, blob.key})

        assert {:ok, stream} = Operations.stream_download(blob, scope: scopes[@kind])
        assert Enum.join(stream) == "bytes"
        assert seen?(Capture.captured_download_context(blob.key), tenant)
      end

      test "run_analyzer/3", %{scopes: scopes, tenant: tenant, post: post} do
        {:ok, %{blob: blob}} =
          Operations.attach(post, :doc, "one\ntwo",
            filename: "a.txt",
            content_type: "text/plain",
            tenant: tenant
          )

        Process.delete({Capture, :download, blob.key})

        assert {:ok, blob} =
                 Operations.run_analyzer(blob, :test_analyzer, scope: scopes[@kind])

        assert blob.ash_storage["analyzers"]["test_analyzer"]["status"] == "complete"
        assert seen?(Capture.captured_download_context(blob.key), tenant)
      end
    end
  end

  test "an explicit option wins over the scope's", %{scopes: scopes, tenant: tenant} do
    other = %{id: "explicit"}

    {:ok, upload} =
      Operations.prepare_direct_upload(Post, :doc,
        filename: "a.txt",
        byte_size: 5,
        scope: scopes[:struct],
        actor: other
      )

    blob = AshStorage.Test.Helpers.prepared_blob!(upload, Blob, tenant: tenant)

    ctx = Capture.captured_direct_upload_context(blob.key)
    assert ctx.actor == other
    assert ctx.tenant == tenant
  end
end
