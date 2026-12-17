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

  test "inspect shows neither the options nor the state" do
    ctx =
      Context.new([bucket: "files", secret_access_key: "an-option-secret"],
        service: :primary,
        state: %{"pad" => "a-state-secret"}
      )

    shown = inspect(ctx)

    refute shown =~ "an-option-secret"
    refute shown =~ "a-state-secret"
    refute shown =~ "files"
    assert shown =~ ":primary"
  end

  test "has no expected MD5: the checksum to verify is in the source" do
    refute Map.has_key?(Context.new([]), :expected_md5)
  end
end
