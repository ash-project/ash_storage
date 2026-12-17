defmodule AshStorage.BlobResourceTest do
  use ExUnit.Case, async: true

  alias AshStorage.Test.Blob
  alias AshStorage.Token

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
      assert attr.type == Ash.Type.String
      assert attr.allow_nil? == false
    end

    test "has metadata attribute with default" do
      attr = Ash.Resource.Info.attribute(Blob, :metadata)
      assert attr.type == Ash.Type.Map
      assert attr.default == %{}
    end

    test "inspect of a blob does not show its state" do
      blob =
        struct(Blob,
          key: "a-key",
          ash_storage: %{"v" => 1, "service" => %{"pad" => "a-secret-pad"}}
        )

      assert Ash.Resource.Info.attribute(Blob, :ash_storage).sensitive?
      refute inspect(blob) =~ "a-secret-pad"
      assert inspect(blob) =~ "a-key"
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

  describe "signing_secret" do
    @doc false
    def secret, do: "secret-from-a-function"

    test "takes a string, a list, a function, a capture and an MFA" do
      for {source, expected} <- [
            {~s("literal-secret"), "literal-secret"},
            {~s(["new-secret", "old-secret"]), "new-secret"},
            {~s[fn -> "fn-secret" end], "fn-secret"},
            {"&#{inspect(__MODULE__)}.secret/0", "secret-from-a-function"},
            {"{#{inspect(__MODULE__)}, :secret, []}", "secret-from-a-function"}
          ] do
        module = compile_blob(source)
        secret = AshStorage.BlobResource.Info.signing_secret(module)
        token = Token.sign(%{"b" => "1"}, secret, purpose: :attach_blob)

        assert {:ok, %{"b" => "1"}} = Token.verify(token, expected, purpose: :attach_blob),
               source
      end
    end

    test "is optional" do
      assert AshStorage.BlobResource.Info.signing_secret(compile_blob(nil)) == nil
    end

    test "refuses other values without printing them" do
      for source <- [
            ~s(""),
            "[]",
            ~s(["REAL-SECRET-VALUE", :oops]),
            ~s(["REAL-SECRET-VALUE", ""]),
            "5",
            ":REAL_SECRET_VALUE",
            "fn REAL_SECRET_VALUE -> REAL_SECRET_VALUE end"
          ] do
        error = assert_raise Spark.Error.DslError, fn -> compile_blob(source) end
        assert Exception.message(error) =~ "signing_secret", source
        refute Exception.message(error) =~ ~r/REAL.SECRET.VALUE/, source
      end
    end
  end

  defp compile_blob(secret_source) do
    module = Module.concat(__MODULE__, "Blob#{System.unique_integer([:positive])}")
    option = if secret_source, do: "signing_secret #{secret_source}", else: ""

    Code.compile_string("""
    defmodule #{inspect(module)} do
      use Ash.Resource,
        domain: AshStorage.Test.OpenDomain,
        data_layer: Ash.DataLayer.Ets,
        extensions: [AshStorage.BlobResource]

      blob do
        #{option}
      end

      attributes do
        uuid_primary_key :id
      end
    end
    """)

    module
  end
end
