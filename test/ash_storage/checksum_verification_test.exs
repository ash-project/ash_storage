defmodule AshStorage.ChecksumVerificationTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers,
    only: [prepared_blob!: 2, signed_id: 3, tmp_path: 1, source: 1, mismatched_source: 1]

  alias AshStorage.Service.Context
  alias AshStorage.Test.ChecksumVerifyingPost
  alias AshStorage.Test.ChecksumVerifyingService

  defp create_post!(title \\ "test post") do
    ChecksumVerifyingPost
    |> Ash.Changeset.for_create(:create, %{title: title})
    |> Ash.create!()
  end

  describe "ChecksumVerifyingService.upload/3" do
    test "stores when the source's checksum matches the body" do
      assert {:ok, %{}} = ChecksumVerifyingService.upload("k", source("hello"), Context.new([]))
      assert {:ok, "hello"} = AshStorage.Service.Test.download("k", [])
    end

    test "rejects when the source's checksum doesn't match the body" do
      assert {:error, %AshStorage.Error.ChecksumMismatch{operation: :upload, key: "k"}} =
               ChecksumVerifyingService.upload("k", mismatched_source("hello"), Context.new([]))

      refute AshStorage.Service.Test.exists?("k")
    end
  end

  describe "Operations.attach hands the service a source it verifies" do
    test "attach succeeds with a verifying service" do
      post = create_post!()

      assert {:ok, %{blob: blob}} =
               AshStorage.Operations.attach(post, :cover_image, "hello world",
                 filename: "hello.txt",
                 content_type: "text/plain"
               )

      assert blob.checksum == stored_sha256("hello world")
      assert {:ok, "hello world"} = AshStorage.Service.Test.download(blob.key, [])
    end
  end

  describe "attach_file/2 hands the service a source it verifies" do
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

      assert blob.checksum == stored_sha256("from disk")
      assert {:ok, "from disk"} = AshStorage.Service.Test.download(blob.key, [])
    end
  end

  describe "AttachBlob auto-confirm (Test service: reports the MD5)" do
    test "attaches when blob.checksum matches storage" do
      data = "direct upload payload"

      {:ok, upload} =
        AshStorage.Operations.prepare_direct_upload(AshStorage.Test.Post, :cover_image,
          filename: "f.txt",
          byte_size: byte_size(data),
          checksum: encoded_md5(data)
        )

      blob = prepared_blob!(upload, AshStorage.Test.Blob)
      :ok = AshStorage.Service.Test.put_direct(upload, data)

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
          byte_size: 8,
          checksum: encoded_md5("expected")
        )

      blob = prepared_blob!(upload, AshStorage.Test.Blob)

      # bytes of the declared size that are not the declared ones
      {:ok, _} =
        AshStorage.Service.Test.upload(
          blob.key,
          source("actually"),
          AshStorage.Service.Context.new([])
        )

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
      assert actual == encoded_md5("actually")

      assert %{state: :pending} =
               Ash.get!(AshStorage.Test.Blob, blob.id, action: :read_blobs, authorize?: false)

      refute AshStorage.Service.Test.exists?(blob.key)
    end

    test "populates blob.checksum from storage when empty at prepare time" do
      data = "no expected md5"

      {:ok, upload} =
        AshStorage.Operations.prepare_direct_upload(AshStorage.Test.Post, :cover_image,
          filename: "f.txt",
          byte_size: byte_size(data)
        )

      blob = prepared_blob!(upload, AshStorage.Test.Blob)

      assert blob.checksum == nil

      :ok = AshStorage.Service.Test.put_direct(upload, data)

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
    test "links silently when the service reports no checksum and blob.checksum is empty" do
      {:ok, upload} =
        AshStorage.Operations.prepare_direct_upload(
          AshStorage.Test.MultipartEtagPost,
          :cover_image,
          filename: "f.txt",
          byte_size: 5
        )

      blob = prepared_blob!(upload, AshStorage.Test.Blob)
      :ok = AshStorage.Service.Test.put_direct(upload, "bytes")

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

    test "fails with a checksum mismatch, and removes the upload, when the service can't report one and blob.checksum is set" do
      {:ok, upload} =
        AshStorage.Operations.prepare_direct_upload(
          AshStorage.Test.MultipartEtagPost,
          :cover_image,
          filename: "f.txt",
          byte_size: 10,
          checksum: encoded_md5("some bytes")
        )

      blob = prepared_blob!(upload, AshStorage.Test.Blob)
      :ok = AshStorage.Service.Test.put_direct(upload, "some bytes")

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

      assert %Ash.Error.Invalid{
               errors: [%AshStorage.Error.ChecksumMismatch{algorithm: :md5, actual: nil}]
             } = error

      assert %{state: :pending} =
               Ash.get!(AshStorage.Test.Blob, blob.id, action: :read_blobs, authorize?: false)

      refute AshStorage.Service.Test.exists?(blob.key)
    end
  end

  describe "VariantGenerator hands the service a source it verifies" do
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
      assert variant.checksum == stored_sha256("HELLO WORLD")
      assert {:ok, "HELLO WORLD"} = AshStorage.Service.Test.download(variant.key, [])
    end
  end

  defp encoded_md5(data), do: data |> :erlang.md5() |> Base.encode64()

  # how the blob stores it: tagged with its algorithm
  defp stored_md5(data), do: "md5:" <> encoded_md5(data)

  defp stored_sha256(data), do: "sha256:" <> Base.encode64(:crypto.hash(:sha256, data))
end
