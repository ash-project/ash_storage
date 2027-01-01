defmodule AshStorage.Pipeline.ServiceTest do
  use ExUnit.Case, async: false

  alias AshStorage.Error.UnknownService
  alias AshStorage.Pipeline
  alias AshStorage.Pipeline.{Scope, Service, Target}
  alias AshStorage.Service.Disk

  # A polymorphic attachment resource for the hosts of this file
  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [
        {"no_service_post", AshStorage.Pipeline.ServiceTest.NoServicePost}
      ]
  end

  defmodule NoServicePost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.Pipeline.ServiceTest.Storage.Attachment)

      has_one_attached(:avatar)
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]
    end
  end

  describe "resolve/2" do
    test "a declared attachment" do
      assert {:ok, %Target{} = target} = Pipeline.resolve(AshStorage.Test.Post, :cover_image)

      assert target.resource == AshStorage.Test.Post
      assert target.attachment.name == :cover_image
      assert target.service == :test
      assert target.blob_resource == AshStorage.Test.Blob
      assert target.attachment_resource == AshStorage.Test.Attachment
    end

    test "an unknown attachment" do
      assert {:error,
              %AshStorage.Error.NotDeclared{
                resource: AshStorage.Test.Post,
                kind: :attachment,
                name: :nope
              }} = Pipeline.resolve(AshStorage.Test.Post, :nope)
    end

    test "a resource with no service" do
      assert {:ok, %Target{service: nil} = target} = Pipeline.resolve(NoServicePost, :avatar)

      assert {:error, %AshStorage.Error.UnknownService{reason: :not_configured}} =
               Service.for_target(target, %Scope{})
    end

    test "a host with no service is `UnknownService` from Operations" do
      assert {:error, %UnknownService{reason: :not_configured, name: nil} = error} =
               AshStorage.Operations.prepare_direct_upload(NoServicePost, :avatar,
                 filename: "a.txt",
                 byte_size: 1
               )

      assert Exception.message(error) ==
               "no storage service is configured for AshStorage.Test.Blob"

      post = Ash.create!(NoServicePost, %{})

      assert {:error, %Ash.Error.Framework{errors: [%UnknownService{reason: :not_configured}]}} =
               AshStorage.Operations.attach(post, :avatar, "data", filename: "a.txt")
    end
  end

  describe "for_target/2" do
    test "gives the definition of the name the host gives, and a context for it" do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: {Disk, root: "/live", base_url: "/files"}]
      )

      on_exit(fn -> Application.delete_env(:ash_storage, AshStorage.Test.Blob) end)

      {:ok, target} = Pipeline.resolve(AshStorage.Test.ConfigurablePost, :avatar)

      assert {:ok, {Disk, context}} =
               Service.for_target(target, %Scope{actor: :me, tenant: "t"})

      assert context.service_opts == [root: "/live", base_url: "/files"]
      assert context.service == :configurable
      assert context.blob_resource == AshStorage.Test.Blob
      assert context.blob == nil
      assert context.resource == AshStorage.Test.ConfigurablePost
      assert {context.actor, context.tenant} == {:me, "t"}
    end
  end

  describe "for_blob/3" do
    setup do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [configurable: {Disk, root: "/live", base_url: "/files"}]
      )

      on_exit(fn -> Application.delete_env(:ash_storage, AshStorage.Test.Blob) end)

      {:ok, target} = Pipeline.resolve(AshStorage.Test.Post, :cover_image)
      blob = %AshStorage.Test.Blob{key: "key", service_name: "configurable"}

      %{blob: blob, target: target, scope: %Scope{actor: :me, tenant: "t"}}
    end

    test "resolves the name on the row, not the one the target gives", ctx do
      assert ctx.target.service == :test
      assert {:ok, {Disk, context}} = Service.for_blob(ctx.blob, ctx.scope, ctx.target)

      assert context.service_opts == [root: "/live", base_url: "/files"]
      assert context.service == :configurable
      assert context.blob == ctx.blob
      assert context.blob_resource == AshStorage.Test.Blob
      assert context.resource == AshStorage.Test.Post
      assert {context.actor, context.tenant} == {:me, "t"}
    end

    test "needs no target", ctx do
      assert {:ok, {Disk, context}} = Service.for_blob(ctx.blob, ctx.scope)

      assert context.service == :configurable
      assert context.resource == nil
      assert {context.actor, context.tenant} == {:me, "t"}
    end

    test "a name the blob resource does not declare is an error, and makes no atom", ctx do
      name = "never_declared_#{System.unique_integer([:positive])}"
      blob = %{ctx.blob | service_name: name}

      assert {:error, %UnknownService{name: ^name, reason: :not_declared}} =
               Service.for_blob(blob, ctx.scope, ctx.target)

      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end
  end

  test "stored_name/1 is the name as text" do
    assert Service.stored_name(:configurable) == "configurable"
  end
end
