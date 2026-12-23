defmodule AshStorage.BuiltinsTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [tmp_path: 1]

  import AshStorage.Test.CompileError

  alias AshStorage.Changes.Builtins
  alias AshStorage.Verifiers.ValidateAttachChanges

  # A polymorphic attachment resource for the hosts of this file
  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [
        {"builtin_post", AshStorage.BuiltinsTest.BuiltinPost},
        {"unknown_attachment_post", AshStorage.BuiltinsTest.UnknownAttachmentPost},
        {"removed_tuple_post", AshStorage.BuiltinsTest.RemovedTuplePost},
        {"removed_module_post", AshStorage.BuiltinsTest.RemovedModulePost},
        {"validated_post", AshStorage.BuiltinsTest.ValidatedPost},
        {"missing_argument_post", AshStorage.BuiltinsTest.MissingArgumentPost},
        {"uuid_argument_post", AshStorage.BuiltinsTest.UuidArgumentPost},
        {"atom_argument_post", AshStorage.BuiltinsTest.AtomArgumentPost},
        {"array_argument_post", AshStorage.BuiltinsTest.ArrayArgumentPost},
        {"string_argument_post", AshStorage.BuiltinsTest.StringArgumentPost},
        {"files_argument_post", AshStorage.BuiltinsTest.FilesArgumentPost}
      ]
  end

  # A blob resource without a `signing_secret`, with a host of its own
  defmodule NoSecretStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      signing_secret: nil,
      hosts: [
        {"no_secret_blob_post", AshStorage.BuiltinsTest.NoSecretBlobPost},
        {"no_secret_file_post", AshStorage.BuiltinsTest.NoSecretFilePost}
      ]
  end

  defmodule SignedId do
    @moduledoc false
    use Ash.Type.NewType, subtype_of: :string
  end

  defmodule NestedSignedId do
    @moduledoc false
    use Ash.Type.NewType, subtype_of: AshStorage.BuiltinsTest.SignedId
  end

  defmodule Slug do
    @moduledoc false
    use Ash.Type.NewType, subtype_of: :ci_string
  end

  defmodule BuiltinPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:test)
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.BuiltinsTest.Storage.Attachment)

      has_one_attached(:cover)
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read]

      create :create do
        primary? true
        argument :cover, :file, allow_nil?: true
        change attach_file(:cover)
      end

      create :create_from_blob do
        argument :cover_blob_id, :string, allow_nil?: true
        change attach_blob(:cover, argument: :cover_blob_id)
      end
    end

    code_interface do
      define :attach_blob, action: :create_from_blob, args: [:cover_blob_id]
    end
  end

  describe "attach_file/2 and attach_blob/2" do
    test "build the change, with the argument defaulting to the attachment's name" do
      assert Builtins.attach_file(:cover) ==
               {AshStorage.Changes.AttachFileArgument, argument: :cover, attachment: :cover}

      assert Builtins.attach_file(:cover, argument: :upload) ==
               {AshStorage.Changes.AttachFileArgument, argument: :upload, attachment: :cover}

      assert Builtins.attach_blob(:cover) ==
               {AshStorage.Changes.AttachBlob, argument: :cover, attachment: :cover}

      assert Builtins.attach_blob(:cover, argument: :cover_blob_id) ==
               {AshStorage.Changes.AttachBlob, argument: :cover_blob_id, attachment: :cover}
    end

    test "refuse any other option" do
      assert_raise ArgumentError, ~r/unknown option :bogus for attach_file\/2/, fn ->
        Builtins.attach_file(:cover, bogus: 1)
      end

      assert_raise ArgumentError, ~r/attach_blob\/2/, fn ->
        Builtins.attach_blob(:cover, argument: "cover")
      end

      assert_raise ArgumentError, ~r/attachment's name/, fn -> Builtins.attach_file("cover") end
    end
  end

  describe "a resource using them without an import" do
    test "has the changes in its actions" do
      changes =
        for name <- [:create, :create_from_blob] do
          [change] = Ash.Resource.Info.action(BuiltinPost, name).changes
          change.change
        end

      assert changes == [
               Builtins.attach_file(:cover),
               Builtins.attach_blob(:cover, argument: :cover_blob_id)
             ]
    end

    test "attaches a file on create" do
      path = tmp_path("ash_storage_builtins_test.txt")
      File.write!(path, "hello")

      post = Ash.create!(BuiltinPost, %{cover: Ash.Type.File.from_path(path)})

      assert Ash.load!(post, cover: :blob).cover.blob.id == post.__metadata__[:cover_blob].id
    end

    test "keeps a code interface function with the same name" do
      {:ok, %{signed_blob_id: signed_id} = upload} =
        AshStorage.Operations.prepare_direct_upload(BuiltinPost, :cover,
          filename: "c.txt",
          byte_size: 1
        )

      blob = AshStorage.Test.Helpers.prepared_blob!(upload, AshStorage.Test.Blob)
      :ok = AshStorage.Service.Test.put_direct(upload, "c")

      assert %BuiltinPost{} = post = BuiltinPost.attach_blob!(signed_id)
      assert post.__metadata__[:cover_blob].id == blob.id
    end
  end

  describe "the verifier" do
    test "rejects an attachment the resource does not declare" do
      error =
        verify_error(:unknown_attachment, "change attach_file(:nope)", "argument :nope, :file")

      assert error.path == [:actions, :create]
      assert error.message =~ ":nope"
      assert error.message =~ ":create"
    end

    test "names the replacement of a removed file-argument change" do
      for {name, change} <- [
            removed_tuple:
              "change {AshStorage.Changes.HandleFileArgument, argument: :cover, attachment: :cover}",
            removed_module: "change AshStorage.Changes.AttachFile"
          ] do
        error = verify_error(name, change, "argument :cover, :file")

        assert error.path == [:actions, :create]
        assert error.message =~ "was removed"
        assert error.message =~ "attach_file/2"
      end

      refute Code.ensure_loaded?(AshStorage.Changes.HandleFileArgument)
      refute Code.ensure_loaded?(AshStorage.Changes.AttachFile)
    end

    test "passes actions whose validations sit next to an attach change" do
      module =
        compile_post(:validated, """
        create :create do
          accept [:title]
          argument :cover, :file, allow_nil?: true
          validate present(:title)
          change attach_file(:cover)
        end

        update :update do
          require_atomic? false
          accept [:title]
          argument :cover, :file, allow_nil?: true
          validate present(:title)
          change attach_file(:cover)
        end
        """)

      assert :ok = ValidateAttachChanges.verify(module.spark_dsl_config())
    end

    test "rejects an argument the action does not have" do
      error = verify_error(:missing_argument, "change attach_file(:cover)", "")

      assert error.path == [:actions, :create]
      assert error.message =~ "argument :cover"
    end

    test "rejects an attach_file/2 argument that holds several files" do
      error =
        verify_error(
          :files_argument,
          "change attach_file(:cover, argument: :files)",
          "argument :files, {:array, :file}"
        )

      assert error.path == [:actions, :create]

      assert error.message ==
               "action :create attaches :cover from the argument :files, of type " <>
                 "{:array, Ash.Type.File}. attach_file/2 takes one file: declare it as " <>
                 "`argument :files, :file`. To attach several files, call " <>
                 "AshStorage.Operations.attach/4 for each of them"
    end

    test "rejects an attach_blob/2 argument that is not a string" do
      for {name, type} <- [
            uuid_argument: ":uuid",
            atom_argument: ":atom",
            array_argument: "{:array, :string}",
            string_argument: inspect(Slug)
          ] do
        error =
          verify_error(name, "change attach_blob(:cover, argument: :id)", "argument :id, #{type}")

        assert error.path == [:actions, :create]
        assert error.message =~ "takes one signed blob id, a string"
        assert error.message =~ "argument :id, :string"
      end

      error =
        verify_error(
          :array_argument,
          "change attach_blob(:cover, argument: :id)",
          "argument :id, {:array, :string}"
        )

      assert error.message =~ "one id at a time"
    end

    test "passes an attach_blob/2 argument that is a string or a string type" do
      for type <- [":string", inspect(SignedId), inspect(NestedSignedId)] do
        module =
          compile_post(:string_argument, """
          create :create do
            argument :id, #{type}
            change attach_blob(:cover, argument: :id)
          end
          """)

        assert :ok = ValidateAttachChanges.verify(module.spark_dsl_config()), type
      end
    end

    test "rejects attach_blob/2 on a blob resource without a signing_secret" do
      module =
        compile_post(
          :no_secret_blob,
          """
          create :create do
            argument :id, :string
            change attach_blob(:cover, argument: :id)
          end
          """,
          NoSecretStorage
        )

      assert {:error, %Spark.Error.DslError{} = error} =
               ValidateAttachChanges.verify(module.spark_dsl_config())

      assert error.message =~ "AshStorage.BuiltinsTest.NoSecretStorage.Blob"
      assert error.message =~ "signing_secret"

      module =
        compile_post(
          :no_secret_file,
          """
          create :create do
            argument :cover, :file
            change attach_file(:cover)
          end
          """,
          NoSecretStorage
        )

      assert :ok = ValidateAttachChanges.verify(module.spark_dsl_config())
    end
  end

  # Compiles a resource whose create action has `change` and `argument`, and
  # runs the verifier on it. Spark prints a verifier's error as a warning once
  # the module is compiled, so the output is captured here and the verifier is
  # called directly.
  defp verify_error(name, change, argument) do
    module =
      compile_post(name, """
      create :create do
        #{argument}
        #{change}
      end
      """)

    assert {:error, %Spark.Error.DslError{} = error} =
             ValidateAttachChanges.verify(module.spark_dsl_config())

    error
  end

  defp compile_post(name, actions, storage \\ nil) do
    module = Module.concat(__MODULE__, Macro.camelize("#{name}_post"))

    resources =
      if storage,
        do: [storage: storage],
        else: [attachment: AshStorage.BuiltinsTest.Storage.Attachment]

    body = """
    attributes do
      attribute :title, :string, public?: true
    end

    actions do
      #{actions}
    end
    """

    compile(host(module, "has_one_attached :cover", [body: body] ++ resources))
    module
  end
end
