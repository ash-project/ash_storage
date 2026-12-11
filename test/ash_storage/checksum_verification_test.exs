defmodule AshStorage.ChecksumVerificationTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [prepared_blob!: 2, signed_id: 3, tmp_path: 1]

  alias AshStorage.Service.Context
  alias AshStorage.Test.ChecksumVerifyingPost
  alias AshStorage.Test.ChecksumVerifyingService

  defp create_post!(title \\ "test post") do
    ChecksumVerifyingPost
    |> Ash.Changeset.for_create(:create, %{title: title})
    |> Ash.create!()
  end

  describe "ChecksumVerifyingService.upload/3" do
    test "stores when expected_md5 matches the body" do
      ctx = Context.put_expected_md5(Context.new([]), encoded_md5("hello"))
      assert :ok = ChecksumVerifyingService.upload("k", "hello", ctx)
      assert {:ok, "hello"} = AshStorage.Service.Test.download("k", [])
    end

    test "rejects when expected_md5 doesn't match the body" do
      ctx = Context.put_expected_md5(Context.new([]), encoded_md5("other"))

      assert {:error, %AshStorage.Error.ChecksumMismatch{operation: :upload, key: "k"}} =
               ChecksumVerifyingService.upload("k", "hello", ctx)

      refute AshStorage.Service.Test.exists?("k")
    end

    test "rejects when expected_md5 is missing" do
      assert {:error, %AshStorage.Error.Invalid{reason: :missing_expected_md5}} =
               ChecksumVerifyingService.upload("k", "hello", Context.new([]))
    end
  end

  describe "Operations.attach threads expected_md5 to the service" do
    test "attach succeeds with a verifying service" do
      post = create_post!()

      assert {:ok, %{blob: blob}} =
               AshStorage.Operations.attach(post, :cover_image, "hello world",
                 filename: "hello.txt",
                 content_type: "text/plain"
               )

      assert blob.checksum == stored_md5("hello world")
      assert {:ok, "hello world"} = AshStorage.Service.Test.download(blob.key, [])
    end
  end

  describe "attach_file/2 threads expected_md5 to the service" do
    test "create_with_image succeeds against a verifying service" do
      path = tmp_path("checksum_attach_file.txt")
      File.write!(path, "from disk")

      post =
        ChecksumVerifyingPost
        |> Ash.Changeset.for_create(:create_with_image, %{
          title: "with image",
          cover_image: Ash.Type.File.from_path(path)
        })
        |> Ash.create!()

      post = Ash.load!(post, cover_image: :blob)
      blob = post.cover_image.blob

      assert blob.checksum == stored_md5("from disk")
      assert {:ok, "from disk"} = AshStorage.Service.Test.download(blob.key, [])
    end
  end

  describe "AttachBlob auto-confirm (Test service: returns content_md5)" do
    test "attaches when blob.checksum matches storage" do
      data = "direct upload payload"

      {:ok, upload} =
        AshStorage.Operations.prepare_direct_upload(AshStorage.Test.Post, :cover_image,
          filename: "f.txt",
          checksum: encoded_md5(data)
        )

      blob = prepared_blob!(upload, AshStorage.Test.Blob)

      :ok = AshStorage.Service.Test.upload(blob.key, data, AshStorage.Service.Context.new([]))

      post =
        AshStorage.Test.Post
        |> Ash.Changeset.for_create(:create, %{title: "p"})
        |> Ash.create!()

      assert {:ok, _post} =
               post
               |> Ash.Changeset.for_update(:attach_blob, %{
                 cover_image_blob_id: signed_id(blob, post.__struct__, :cover_image)
               })
               |> Ash.update()
    end

    test "fails with checksum_mismatch when blob.checksum disagrees with storage" do
      {:ok, upload} =
        AshStorage.Operations.prepare_direct_upload(AshStorage.Test.Post, :cover_image,
          filename: "f.txt",
          checksum: encoded_md5("expected")
        )

      blob = prepared_blob!(upload, AshStorage.Test.Blob)

      :ok =
        AshStorage.Service.Test.upload(blob.key, "actual", AshStorage.Service.Context.new([]))

      post =
        AshStorage.Test.Post
        |> Ash.Changeset.for_create(:create, %{title: "p"})
        |> Ash.create!()

      assert {:error, error} =
               post
               |> Ash.Changeset.for_update(:attach_blob, %{
                 cover_image_blob_id: signed_id(blob, post.__struct__, :cover_image)
               })
               |> Ash.update()

      assert %Ash.Error.Invalid{
               errors: [%AshStorage.Error.ChecksumMismatch{expected: expected, actual: actual}]
             } = error

      assert expected == encoded_md5("expected")
      assert actual == encoded_md5("actual")
    end

    test "populates blob.checksum from storage when empty at prepare time" do
      data = "no expected md5"

      {:ok, upload} =
        AshStorage.Operations.prepare_direct_upload(AshStorage.Test.Post, :cover_image,
          filename: "f.txt"
        )

      blob = prepared_blob!(upload, AshStorage.Test.Blob)

      assert blob.checksum == nil

      :ok = AshStorage.Service.Test.upload(blob.key, data, AshStorage.Service.Context.new([]))

      post =
        AshStorage.Test.Post
        |> Ash.Changeset.for_create(:create, %{title: "p"})
        |> Ash.create!()

      assert {:ok, _post} =
               post
               |> Ash.Changeset.for_update(:attach_blob, %{
                 cover_image_blob_id: signed_id(blob, post.__struct__, :cover_image)
               })
               |> Ash.update()

      reloaded = Ash.get!(AshStorage.Test.Blob, blob.id)
      assert reloaded.checksum == stored_md5(data)
    end
  end

  describe "AttachBlob auto-confirm fallbacks" do
    test "links without verification when service does not implement head/2" do
      {:ok, upload} =
        AshStorage.Operations.prepare_direct_upload(AshStorage.Test.NoHeadPost, :cover_image,
          filename: "f.txt"
        )

      blob = prepared_blob!(upload, AshStorage.Test.Blob)

      :ok =
        AshStorage.Service.Test.upload(blob.key, "anything", AshStorage.Service.Context.new([]))

      post =
        AshStorage.Test.NoHeadPost
        |> Ash.Changeset.for_create(:create, %{title: "p"})
        |> Ash.create!()

      assert {:ok, _post} =
               post
               |> Ash.Changeset.for_update(:attach_blob, %{
                 cover_image_blob_id: signed_id(blob, post.__struct__, :cover_image)
               })
               |> Ash.update()
    end

    test "links silently when service returns multipart-style ETag and blob.checksum empty" do
      {:ok, upload} =
        AshStorage.Operations.prepare_direct_upload(
          AshStorage.Test.MultipartEtagPost,
          :cover_image,
          filename: "f.txt"
        )

      blob = prepared_blob!(upload, AshStorage.Test.Blob)

      post =
        AshStorage.Test.MultipartEtagPost
        |> Ash.Changeset.for_create(:create, %{title: "p"})
        |> Ash.create!()

      assert {:ok, _post} =
               post
               |> Ash.Changeset.for_update(:attach_blob, %{
                 cover_image_blob_id: signed_id(blob, post.__struct__, :cover_image)
               })
               |> Ash.update()
    end

    test "fails with :checksum_unverifiable when service can't report and blob.checksum is set" do
      {:ok, upload} =
        AshStorage.Operations.prepare_direct_upload(
          AshStorage.Test.MultipartEtagPost,
          :cover_image,
          filename: "f.txt",
          checksum: encoded_md5("some bytes")
        )

      blob = prepared_blob!(upload, AshStorage.Test.Blob)

      post =
        AshStorage.Test.MultipartEtagPost
        |> Ash.Changeset.for_create(:create, %{title: "p"})
        |> Ash.create!()

      assert {:error, error} =
               post
               |> Ash.Changeset.for_update(:attach_blob, %{
                 cover_image_blob_id: signed_id(blob, post.__struct__, :cover_image)
               })
               |> Ash.update()

      assert Exception.message(error) =~ "checksum_unverifiable"
      refute Exception.message(error) =~ "does not match"
    end
  end

  describe "VariantGenerator threads expected_md5 to the service" do
    test "eager variant uploads through the verifying service" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :document, "hello world",
          filename: "doc.txt",
          content_type: "text/plain"
        )

      blob = Ash.load!(blob, :variants)
      variant = Enum.find(blob.variants, &(&1.variant_name == "eager_uppercase"))

      assert variant
      assert variant.checksum == stored_md5("HELLO WORLD")
      assert {:ok, "HELLO WORLD"} = AshStorage.Service.Test.download(variant.key, [])
    end
  end

  defp encoded_md5(data), do: data |> :erlang.md5() |> Base.encode64()

  # how the blob stores it: tagged with its algorithm
  defp stored_md5(data), do: "md5:" <> encoded_md5(data)
end
