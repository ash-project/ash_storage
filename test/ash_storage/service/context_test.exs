defmodule AshStorage.Service.ContextTest do
  use ExUnit.Case, async: true

  alias AshStorage.Service.Context

  describe "new/2" do
    test "defaults the new blob-metadata fields to nil" do
      ctx = Context.new([])

      assert ctx.content_type == nil
      assert ctx.filename == nil
    end

    test "accepts :content_type and :filename in extras" do
      ctx = Context.new([], content_type: "image/jpeg", filename: "cover.jpg")

      assert ctx.content_type == "image/jpeg"
      assert ctx.filename == "cover.jpg"
    end
  end

  test "has no expected MD5: the checksum to verify is in the source" do
    refute Map.has_key?(Context.new([]), :expected_md5)
  end
end
