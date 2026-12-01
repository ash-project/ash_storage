defmodule AshStorage.AttachmentResourceTest do
  use ExUnit.Case, async: true

  alias AshStorage.Test.Attachment
  alias AshStorage.Test.IntegerAttachment
  alias AshStorage.Test.MultiAttachment
  alias AshStorage.Test.PolymorphicAttachment

  describe "belongs_to_resource" do
    test "has name attribute" do
      attr = Ash.Resource.Info.attribute(Attachment, :name)
      assert attr.type == Ash.Type.String
      assert attr.allow_nil? == false
    end

    test "does not have record_type or record_id" do
      assert Ash.Resource.Info.attribute(Attachment, :record_type) == nil
      assert Ash.Resource.Info.attribute(Attachment, :record_id) == nil
    end

    test "belongs_to post" do
      rel = Ash.Resource.Info.relationship(Attachment, :post)
      assert rel.type == :belongs_to
      assert rel.destination == AshStorage.Test.Post
    end
  end

  describe "multiple belongs_to_resource" do
    test "has name attribute" do
      attr = Ash.Resource.Info.attribute(MultiAttachment, :name)
      assert attr.type == Ash.Type.String
      assert attr.allow_nil? == false
    end

    test "does not have record_type or record_id" do
      assert Ash.Resource.Info.attribute(MultiAttachment, :record_type) == nil
      assert Ash.Resource.Info.attribute(MultiAttachment, :record_id) == nil
    end

    test "belongs_to post with nullable FK" do
      rel = Ash.Resource.Info.relationship(MultiAttachment, :post)
      assert rel.type == :belongs_to
      assert rel.destination == AshStorage.Test.Post
      assert rel.allow_nil? == true
    end

    test "belongs_to comment with nullable FK" do
      rel = Ash.Resource.Info.relationship(MultiAttachment, :comment)
      assert rel.type == :belongs_to
      assert rel.destination == AshStorage.Test.Comment
      assert rel.allow_nil? == true
    end
  end

  describe "no belongs_to_resource (polymorphic)" do
    test "has name attribute" do
      attr = Ash.Resource.Info.attribute(PolymorphicAttachment, :name)
      assert attr.type == Ash.Type.String
      assert attr.allow_nil? == false
    end

    test "has record_type and record_id" do
      attr = Ash.Resource.Info.attribute(PolymorphicAttachment, :record_type)
      assert attr.type == Ash.Type.String
      assert attr.allow_nil? == false

      attr = Ash.Resource.Info.attribute(PolymorphicAttachment, :record_id)
      assert attr.type == Ash.Type.String
      assert attr.allow_nil? == false
    end

    test "no belongs_to relationships besides blob" do
      rels = Ash.Resource.Info.relationships(PolymorphicAttachment)
      assert length(rels) == 1
      assert hd(rels).name == :blob
    end
  end

  describe "belongs_to_resource with attribute_type" do
    test "generates FK attribute with the specified type" do
      attr = Ash.Resource.Info.attribute(IntegerAttachment, :post_id)
      assert attr.type == Ash.Type.Integer
    end

    test "defaults to UUID type when attribute_type is not set" do
      attr = Ash.Resource.Info.attribute(Attachment, :post_id)
      assert attr.type == Ash.Type.UUID
    end
  end

  describe "common (all modes)" do
    test "all have the generated actions, none of them primary, and the fallback read" do
      for resource <- [Attachment, MultiAttachment, PolymorphicAttachment] do
        actions = resource |> Ash.Resource.Info.actions() |> Map.new(&{&1.name, &1})

        assert Map.keys(actions) |> Enum.sort() ==
                 [:create_attachment, :destroy_attachment, :read, :read_attachments]

        assert Enum.filter(Map.values(actions), & &1.primary?) == [actions.read]
        assert actions.destroy_attachment.atomic_upgrade_with == :read_attachments
      end
    end

    test "all belong to blob" do
      for resource <- [Attachment, MultiAttachment, PolymorphicAttachment] do
        rel = Ash.Resource.Info.relationship(resource, :blob)
        assert rel.type == :belongs_to
        assert rel.destination == AshStorage.Test.Blob
        assert rel.allow_nil? == false
      end
    end
  end
end
