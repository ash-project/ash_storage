defmodule AshStorage.Service.ContextTest do
  use ExUnit.Case, async: true

  alias AshStorage.Service.Context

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
