defmodule AshStorage.ResourceTest do
  use ExUnit.Case, async: false

  alias AshStorage.Info

  describe "DSL introspection" do
    test "reads has_one attachments" do
      attachments = Info.has_one_attachments(AshStorage.Test.Post)
      assert length(attachments) == 1
      assert [att] = attachments
      assert att.name == :cover_image
      assert att.type == :one
    end

    test "reads has_many attachments" do
      attachments = Info.has_many_attachments(AshStorage.Test.Post)
      assert length(attachments) == 1
      assert [att] = attachments
      assert att.name == :documents
      assert att.type == :many
      assert att.dependent == :detach
    end

    test "reads all attachments" do
      attachments = Info.attachments(AshStorage.Test.Post)
      assert length(attachments) == 2
      names = Enum.map(attachments, & &1.name)
      assert :cover_image in names
      assert :documents in names
    end

    test "looks up attachment by name" do
      assert {:ok, att} = Info.attachment(AshStorage.Test.Post, :cover_image)
      assert att.name == :cover_image
      assert att.type == :one
    end

    test "returns error for unknown attachment" do
      assert :error = Info.attachment(AshStorage.Test.Post, :nonexistent)
    end

    test "reads default service from section" do
      assert {:ok, :test} = Info.storage_service(AshStorage.Test.Post)
    end

    test "reads the blob resource from the attachment resource" do
      assert Info.storage_blob_resource(AshStorage.Test.Post) == {:ok, AshStorage.Test.Blob}
      assert Info.storage_blob_resource!(AshStorage.Test.Post) == AshStorage.Test.Blob

      assert Info.storage_blob_resource(AshStorage.Test.Post.spark_dsl_config()) ==
               {:ok, AshStorage.Test.Blob}
    end

    test "a resource without a `storage` section has no blob resource" do
      assert Info.storage_blob_resource(AshStorage.Test.Blob) == :error

      assert_raise RuntimeError, ~r/attachment_resource/, fn ->
        Info.storage_blob_resource!(AshStorage.Test.Blob)
      end
    end

    test "attachment defaults dependent to :purge" do
      {:ok, att} = Info.attachment(AshStorage.Test.Post, :cover_image)
      assert att.dependent == :purge
    end
  end

  describe "service_for_attachment/2" do
    test "returns DSL service by default" do
      {:ok, att} = Info.attachment(AshStorage.Test.Post, :cover_image)

      assert {:ok, :test} = Info.service_for_attachment(AshStorage.Test.Post, att)
    end

    test "an attachment's name comes before the resource's" do
      {:ok, att} = Info.attachment(AshStorage.Test.ConfigurablePost, :mirrored_avatar)

      assert {:ok, :mirrored} = Info.service_for_attachment(AshStorage.Test.ConfigurablePost, att)
    end
  end
end
