defmodule AshStorage.DirectUploadConfirmationPgTest do
  # A direct upload that does not match, attached inside a transaction the
  # caller opened: the object is deleted and the row stays pending, as
  # outside one
  use AshStorage.RepoCase, async: false

  import AshStorage.Test.Helpers, only: [prepared_blob!: 2, signed_id: 3, source: 1]

  alias AshStorage.Operations
  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: Store

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.DirectUploadConfirmationPgTest.Post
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
      blob_resource(AshStorage.DirectUploadConfirmationPgTest.Storage.Blob)
      attachment_resource(AshStorage.DirectUploadConfirmationPgTest.Storage.Attachment)

      has_one_attached(:cover_image)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]

      update :attach_cover_image_blob do
        require_atomic? false
        argument :cover_image_blob_id, :string, allow_nil?: true
        change attach_blob(:cover_image, argument: :cover_image_blob_id)
      end
    end
  end

  test "inside the caller's transaction, the object is deleted and the row comes back pending" do
    {:ok, upload} =
      Operations.prepare_direct_upload(Post, :cover_image, filename: "h.txt", byte_size: 5)

    blob = prepared_blob!(upload, Storage.Blob)
    {:ok, _} = Store.upload(blob.key, source("hello!"), Context.new([]))
    post = Ash.create!(Post, %{title: "p"})

    # the failed action rolls the caller's transaction back
    assert {:error, %Ash.Changeset{errors: [%Ash.Error.Changes.InvalidArgument{} = error]}} =
             AshStorage.TestRepo.transaction(fn ->
               post
               |> Ash.Changeset.for_update(:attach_cover_image_blob, %{
                 cover_image_blob_id: signed_id(blob, Post, :cover_image)
               })
               |> Ash.update()
             end)

    assert error.vars[:reason] == :byte_size

    refute Store.exists?(blob.key)

    assert %{state: :pending} =
             Ash.get!(Storage.Blob, blob.id, action: :read_blobs, authorize?: false)
  end
end
