defmodule AshStorage.OperationsTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [tmp_path: 1]

  alias AshStorage.Operations

  defp create_post!(title \\ "test post") do
    AshStorage.Test.Post
    |> Ash.Changeset.for_create(:create, %{title: title})
    |> Ash.create!()
  end

  describe "attach/4" do
    test "uploads file and creates blob + attachment" do
      post = create_post!()

      assert {:ok, %{blob: blob, attachment: attachment}} =
               Operations.attach(post, :cover_image, "hello world",
                 filename: "hello.txt",
                 content_type: "text/plain"
               )

      assert blob.filename == "hello.txt"
      assert blob.content_type == "text/plain"
      assert blob.byte_size == 11
      assert blob.checksum == "sha256:" <> Base.encode64(:crypto.hash(:sha256, "hello world"))
      assert blob.service_name == "test"

      assert attachment.name == "cover_image"
      assert attachment.blob_id == blob.id

      # File is in the service
      assert AshStorage.Service.Test.exists?(blob.key)
      assert {:ok, "hello world"} = AshStorage.Service.Test.download(blob.key, [])
    end

    test "accepts Ash.Type.File" do
      post = create_post!()
      path = tmp_path("ash_storage_test_file.txt")
      File.write!(path, "file type data")

      file = Ash.Type.File.from_path(path)

      {:ok, %{blob: blob}} =
        Operations.attach(post, :cover_image, file,
          filename: "from_file_type.txt",
          content_type: "text/plain"
        )

      assert blob.filename == "from_file_type.txt"
      assert {:ok, "file type data"} = AshStorage.Service.Test.download(blob.key, [])
    end

    test "accepts %Plug.Upload{} and uploads the file bytes (not the path string)" do
      # Regression: before the dedicated `read_io/1` clause, the struct's
      # `:path` was a binary that matched the generic `is_binary/1` clause
      # and the literal path string was uploaded as the blob body.
      post = create_post!()
      path = tmp_path("ash_storage_plug_upload_test.bin")
      contents = "actual file bytes via Plug.Upload"
      File.write!(path, contents)

      upload = %Plug.Upload{
        path: path,
        filename: "via-plug.bin",
        content_type: "application/octet-stream"
      }

      {:ok, %{blob: blob}} =
        Operations.attach(post, :cover_image, upload,
          filename: upload.filename,
          content_type: upload.content_type
        )

      # Bytes stored = file contents, NOT the path string. byte_size is the
      # most economical proof — a regression would store the ~50-char path.
      assert blob.byte_size == byte_size(contents)
      assert {:ok, ^contents} = AshStorage.Service.Test.download(blob.key, [])
    end

    test "stores custom metadata on blob" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        Operations.attach(post, :cover_image, "data",
          filename: "photo.jpg",
          metadata: %{"width" => 100, "height" => 200}
        )

      assert blob.metadata == %{"width" => 100, "height" => 200}
    end

    test "handles iodata input" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        Operations.attach(post, :cover_image, ["hello", " ", "world"], filename: "hello.txt")

      assert blob.byte_size == 11
      assert {:ok, "hello world"} = AshStorage.Service.Test.download(blob.key, [])
    end

    test "returns error for unknown attachment name" do
      post = create_post!()

      assert {:error, %AshStorage.Error.NotDeclared{kind: :attachment, name: :nonexistent}} =
               Operations.attach(post, :nonexistent, "data", filename: "f.txt")

      assert AshStorage.Service.Test.list_keys() == []
    end
  end

  describe "detach/3" do
    test "detaches specific blob from has_many_attached" do
      post = create_post!()

      {:ok, %{blob: blob1}} =
        Operations.attach(post, :documents, "doc1", filename: "d1.txt")

      {:ok, %{blob: blob2}} =
        Operations.attach(post, :documents, "doc2", filename: "d2.txt")

      assert {:ok, [detached]} = Operations.detach(post, :documents, blob_id: blob1.id)
      assert detached.blob_id == blob1.id
      assert [%{blob_id: left}] = Ash.load!(post, :documents).documents
      assert left == blob2.id

      # Both files still in storage
      assert AshStorage.Service.Test.exists?(blob1.key)
      assert AshStorage.Service.Test.exists?(blob2.key)
    end

    test "returns error when blob_id missing for has_many" do
      post = create_post!()
      Operations.attach(post, :documents, "doc", filename: "d.txt")

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.Required{} = required]}} =
               Operations.detach(post, :documents)

      assert required.field == :blob_id
      assert required.type == :argument
    end

    test "stamps the blob's updated_at" do
      post = create_post!()
      {:ok, %{blob: blob}} = Operations.attach(post, :cover_image, "x", filename: "x.txt")
      past = DateTime.add(DateTime.utc_now(), -3, :day)
      Ash.Seed.update!(blob, %{updated_at: past})

      assert {:ok, _} = Operations.detach(post, :cover_image)

      {:ok, detached} = Ash.get(blob.__struct__, blob.id, action: :read_blobs, authorize?: false)
      assert DateTime.diff(detached.updated_at, past) > 60
    end

    test "of a has_one with another blob's id detaches nothing" do
      post = create_post!()
      {:ok, %{blob: first}} = Operations.attach(post, :cover_image, "one", filename: "1.txt")
      {:ok, %{blob: second}} = Operations.attach(post, :cover_image, "two", filename: "2.txt")

      assert {:ok, []} = Operations.detach(post, :cover_image, blob_id: first.id)

      assert {:ok, updated} =
               Ash.update(post, %{blob_id: first.id}, action: :detach_cover_image)

      assert updated.__metadata__.cover_image_detached == []
      assert Ash.load!(post, cover_image: :blob).cover_image.blob.id == second.id
    end
  end

  describe "purge/3" do
    test "purges specific blob from has_many_attached" do
      post = create_post!()

      {:ok, %{blob: blob1}} =
        Operations.attach(post, :documents, "doc1", filename: "d1.txt")

      {:ok, %{blob: blob2}} =
        Operations.attach(post, :documents, "doc2", filename: "d2.txt")

      assert {:ok, [_]} = Operations.purge(post, :documents, blob_id: blob1.id)

      refute AshStorage.Service.Test.exists?(blob1.key)
      assert AshStorage.Service.Test.exists?(blob2.key)
    end

    test "purges all has_many_attached with :all option" do
      post = create_post!()

      {:ok, %{blob: blob1}} =
        Operations.attach(post, :documents, "doc1", filename: "d1.txt")

      {:ok, %{blob: blob2}} =
        Operations.attach(post, :documents, "doc2", filename: "d2.txt")

      assert {:ok, purged} = Operations.purge(post, :documents, all: true)
      assert length(purged) == 2

      refute AshStorage.Service.Test.exists?(blob1.key)
      refute AshStorage.Service.Test.exists?(blob2.key)
    end

    test "returns error when blob_id missing for has_many" do
      post = create_post!()
      Operations.attach(post, :documents, "doc", filename: "d.txt")

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.Required{} = required]}} =
               Operations.purge(post, :documents)

      assert required.field == :blob_id
      assert required.type == :argument
    end

    test "of a has_one with another blob's id keeps the row and the file" do
      post = create_post!()
      {:ok, %{blob: first}} = Operations.attach(post, :cover_image, "one", filename: "1.txt")
      {:ok, %{blob: second}} = Operations.attach(post, :cover_image, "two", filename: "2.txt")

      assert {:ok, []} = Operations.purge(post, :cover_image, blob_id: first.id)

      assert {:ok, updated} = Ash.update(post, %{blob_id: first.id}, action: :purge_cover_image)
      assert updated.__metadata__.cover_image_purged == []

      assert Ash.load!(post, cover_image: :blob).cover_image.blob.id == second.id
      assert AshStorage.Service.Test.exists?(second.key)
    end
  end

  describe "a has_one with the id of the blob it holds" do
    test "is detached, and purged, also with the id as other text of the same UUID" do
      post = create_post!()
      {:ok, %{blob: blob}} = Operations.attach(post, :cover_image, "one", filename: "1.txt")

      assert {:ok, [%{blob_id: id}]} =
               Operations.detach(post, :cover_image, blob_id: String.upcase(blob.id))

      assert id == blob.id
      assert AshStorage.Service.Test.exists?(blob.key)

      {:ok, %{blob: blob}} = Operations.attach(post, :cover_image, "two", filename: "2.txt")
      assert {:ok, [_]} = Operations.purge(post, :cover_image, blob_id: blob.id)
      refute AshStorage.Service.Test.exists?(blob.key)
      assert Ash.load!(post, :cover_image).cover_image == nil
    end
  end
end
