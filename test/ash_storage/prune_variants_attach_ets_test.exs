defmodule AshStorage.PruneVariantsAttachEtsTest do
  # As `AshStorage.PruneVariantsAttachTest`, on ETS, which has no
  # transactions: the attach is refused before it removes or writes a row,
  # so the record keeps the file it had
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [signed_id: 3]

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      hosts: [{"post", AshStorage.PruneVariantsAttachEtsTest.Post}]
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
      service(:test)
      blob_resource(AshStorage.PruneVariantsAttachEtsTest.Storage.Blob)
      attachment_resource(AshStorage.PruneVariantsAttachEtsTest.Storage.Attachment)

      has_one_attached(:plain)

      has_one_attached :doc do
        variant(:first, AshStorage.Test.UppercaseVariant, generate: :eager)
        variant(:second, AshStorage.PruneVariantsAttachTest.PruningVariant, generate: :eager)
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]

      update :update_doc_blob do
        require_atomic? false
        argument :doc_blob_id, :string, allow_nil?: true

        change attach_blob(:doc, argument: :doc_blob_id)
      end
    end
  end

  @blob Storage.Blob

  defp attach_doc(post, source) do
    id = signed_id(source, Post, :doc)

    post
    |> Ash.Changeset.for_update(:update_doc_blob, %{doc_blob_id: id})
    |> Ash.update()
  end

  defp rows(attrs) do
    Storage.Attachment
    |> Ash.Query.filter(^attrs)
    |> Ash.read!(action: :read_attachments, authorize?: false)
  end

  test "a refused attach leaves the record's rows and the file it had" do
    holder = Ash.create!(Post, %{})

    {:ok, %{blob: source}} =
      Operations.attach(holder, :plain, "hello", filename: "p.txt", content_type: "text/plain")

    post = Ash.create!(Post, %{})

    {:ok, %{blob: old}} =
      Operations.attach(post, :doc, "old", filename: "o.txt", content_type: "text/plain")

    before = rows(name: "doc")
    assert [%{blob_id: old_id}] = before
    assert old_id == old.id

    Process.put(:prune_in_transform, @blob)
    assert {:error, error} = attach_doc(post, source)
    assert_received {:pruned, {:ok, %{stale: 1, purged: 1}}}
    assert %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]} = error

    assert rows(name: "doc") == before

    assert {:ok, %{state: :stored}} =
             Ash.get(@blob, old.id, action: :read_blobs, authorize?: false)

    assert Store.exists?(old.key)

    assert {:ok, _} = attach_doc(post, source)
    assert [%{blob_id: source_id}] = rows(name: "doc")
    assert source_id == source.id
  end
end
