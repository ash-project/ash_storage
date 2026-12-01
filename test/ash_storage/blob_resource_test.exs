defmodule AshStorage.BlobResourceTest do
  use ExUnit.Case, async: true

  alias AshStorage.Test.Blob

  describe "attributes" do
    test "has key attribute" do
      attr = Ash.Resource.Info.attribute(Blob, :key)
      assert attr.type == Ash.Type.String
      assert attr.allow_nil? == false
    end

    test "has filename attribute" do
      attr = Ash.Resource.Info.attribute(Blob, :filename)
      assert attr.type == Ash.Type.String
      assert attr.allow_nil? == false
    end

    test "has content_type attribute" do
      attr = Ash.Resource.Info.attribute(Blob, :content_type)
      assert attr.type == Ash.Type.String
      assert attr.allow_nil? == true
    end

    test "has byte_size attribute" do
      attr = Ash.Resource.Info.attribute(Blob, :byte_size)
      assert attr.type == Ash.Type.Integer
      assert attr.allow_nil? == true
    end

    test "has checksum attribute" do
      attr = Ash.Resource.Info.attribute(Blob, :checksum)
      assert attr.type == Ash.Type.String
      assert attr.allow_nil? == true
    end

    test "has service_name attribute" do
      attr = Ash.Resource.Info.attribute(Blob, :service_name)
      assert attr.type == Ash.Type.Atom
      assert attr.allow_nil? == false
    end

    test "has metadata attribute with default" do
      attr = Ash.Resource.Info.attribute(Blob, :metadata)
      assert attr.type == Ash.Type.Map
      assert attr.default == %{}
    end
  end

  describe "actions" do
    test "the library's read has optional keyset pagination" do
      action = Ash.Resource.Info.action(Blob, :read_blobs)
      assert action.pagination.keyset?
      refute action.pagination.required?
    end

    test "the generated updates and destroys upgrade through the library's read" do
      for %{type: type} = action <- Ash.Resource.Info.actions(Blob),
          type in [:update, :destroy] do
        assert action.atomic_upgrade_with == :read_blobs, inspect(action.name)
      end
    end

    test "the generated relationships read through the library's read" do
      for name <- [:source_blob, :variants] do
        assert Ash.Resource.Info.relationship(Blob, name).read_action == :read_blobs
      end

      assert Ash.Resource.Info.relationship(AshStorage.Test.Attachment, :blob).read_action ==
               :read_blobs

      assert Ash.Resource.Info.relationship(AshStorage.Test.Post, :cover_image).read_action ==
               :read_attachments
    end
  end
end
