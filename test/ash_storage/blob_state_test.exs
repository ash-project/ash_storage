defmodule AshStorage.BlobStateTest do
  # A blob's `state` through its life, and the timestamps of blob and
  # attachment rows
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [direct_upload!: 4, prepared_blob!: 2, signed_id: 3]

  alias AshStorage.Operations
  alias AshStorage.Pipeline.{Purge, Scope}
  alias AshStorage.Test.{Blob, NoHeadPost, Post}

  defp post!(resource \\ Post), do: Ash.create!(resource, %{title: "state"})

  defp reload(blob), do: Ash.get!(Blob, blob.id)

  # a direct upload attached through the host's `:attach_blob` action
  defp adopt(post, blob) do
    post
    |> Ash.Changeset.for_update(:attach_blob, %{
      cover_image_blob_id: signed_id(blob, post.__struct__, :cover_image)
    })
    |> Ash.update()
  end

  test "a blob prepared for a direct upload is :pending, with its timestamps" do
    {:ok, upload} = Operations.prepare_direct_upload(Post, :cover_image, filename: "d.txt")
    blob = prepared_blob!(upload, Blob)

    assert blob.state == :pending
    assert %DateTime{} = blob.inserted_at
    assert %DateTime{} = blob.updated_at
  end

  test "the attach that adopts a direct upload makes it :stored, without head/2" do
    post = post!(NoHeadPost)
    blob = direct_upload!(NoHeadPost, :cover_image, "d", [])
    assert reload(blob).state == :pending

    assert {:ok, _} = adopt(post, blob)
    assert reload(blob).state == :stored
  end

  test "a second record adopting a stored blob does not move its updated_at" do
    blob = direct_upload!(NoHeadPost, :cover_image, "d", [])
    {:ok, _} = adopt(post!(NoHeadPost), blob)
    stored = reload(blob)

    {:ok, _} = adopt(post!(NoHeadPost), blob)

    again = reload(blob)
    assert again.state == :stored
    assert again.updated_at == stored.updated_at
  end

  test "updated_at moves when the state changes" do
    {:ok, %{blob: blob}} = Operations.attach(post!(), :cover_image, "x", filename: "x.txt")
    blob = reload(blob)

    {:ok, marked} = Purge.mark(blob, %Scope{})

    assert marked.state == :purging
    assert DateTime.compare(marked.updated_at, blob.updated_at) == :gt
    assert marked.inserted_at == blob.inserted_at
  end

  test "an attachment row has inserted_at" do
    {:ok, %{attachment: attachment}} =
      Operations.attach(post!(), :cover_image, "x", filename: "x.txt")

    assert %DateTime{} = attachment.inserted_at
  end

  test "a blob resource that declares its timestamps keeps them" do
    module = Module.concat(__MODULE__, OwnTimestampsBlob)

    Code.compile_string("""
    defmodule #{inspect(module)} do
      use Ash.Resource,
        domain: AshStorage.Test.OpenDomain,
        data_layer: Ash.DataLayer.Ets,
        extensions: [AshStorage.BlobResource]

      blob do
      end

      attributes do
        uuid_primary_key :id
        create_timestamp :inserted_at, public?: true
        update_timestamp :updated_at, public?: true
      end
    end
    """)

    for name <- [:inserted_at, :updated_at] do
      assert Ash.Resource.Info.attribute(module, name).public?
    end
  end
end
