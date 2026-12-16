defmodule AshStorage.PruneVariantsAttachTest do
  # A prune that runs while an attach generates its eager variants, forced in
  # one process: the second variant's transform calls the prune, which
  # removes the first, already generated, before the attach links the blob.
  # On Postgres, so that the failed attach rolls its attachment row back.
  use AshStorage.RepoCase, async: false

  import AshStorage.Test.Helpers, only: [signed_id: 3]

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.PruneVariantsAttachTest.Post
  end

  # Prunes the blob resource once, when the calling process asks for it
  defmodule PruningVariant do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def transform(source_path, dest_path, _opts) do
      if blob_resource = Process.delete(:prune_in_transform) do
        send(self(), {:pruned, Operations.prune_variants(blob_resource)})
      end

      File.cp!(source_path, dest_path)
      {:ok, %{}}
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
      blob_resource(AshStorage.PruneVariantsAttachTest.Storage.Blob)
      attachment_resource(AshStorage.PruneVariantsAttachTest.Storage.Attachment)

      has_one_attached(:plain)

      has_one_attached :doc do
        variant(:first, AshStorage.Test.UppercaseVariant, generate: :eager)
        variant(:second, AshStorage.PruneVariantsAttachTest.PruningVariant, generate: :eager)
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]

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

  defp variants(source) do
    @blob
    |> Ash.Query.filter(variant_of_blob_id == ^source.id)
    |> Ash.read!(action: :read_blobs, authorize?: false)
    |> Map.new(&{&1.variant_name, &1})
  end

  test "an eager variant removed before the attach links fails the attach, and attaching again makes it" do
    holder = Ash.create!(Post, %{title: "prune"})

    {:ok, %{blob: source}} =
      Operations.attach(holder, :plain, "hello", filename: "p.txt", content_type: "text/plain")

    [held_by] = rows(blob_id: source.id)
    post = Ash.create!(Post, %{title: "prune"})

    Process.put(:prune_in_transform, @blob)
    assert {:error, error} = attach_doc(post, source)

    # the prune ran in the second variant's transform and took the first
    assert_received {:pruned, {:ok, %{stale: 1, purged: 1}}}
    refute Map.has_key?(variants(source), "first")

    assert Exception.message(error) =~
             "AshStorage removed the variant :first of the blob #{inspect(source.id)} " <>
               "while the blob was being attached through :doc; attaching the blob again makes it"

    assert rows(name: "doc") == []
    assert [^held_by] = rows(blob_id: source.id)

    assert {:ok, %{state: :stored} = unchanged} =
             Ash.get(@blob, source.id, action: :read_blobs, authorize?: false)

    assert unchanged.key == source.key
    assert Store.exists?(source.key)

    # the transform prunes only once
    assert {:ok, _} = attach_doc(post, source)

    assert %{"first" => first, "second" => second} = variants(source)

    for variant <- [first, second] do
      assert {variant.variant_status, variant.state} == {:ready, :stored}
      assert Store.exists?(variant.key)
    end

    assert [_] = rows(name: "doc")
  end
end
