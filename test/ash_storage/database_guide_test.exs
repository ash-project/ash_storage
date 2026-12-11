defmodule AshStorage.DatabaseGuideTest do
  # The resources of the "Database" guide, compiled from the guide itself, so
  # its `references` and `custom_indexes` blocks stay valid; the references
  # AshStorage refuses; and the deletions the default foreign keys refuse
  use AshStorage.RepoCase, async: false

  alias AshStorage.Operations

  @guide Path.expand("../../documentation/topics/database.md", __DIR__)
  @external_resource @guide

  @blocks ~r/```elixir\n(.*?)```/s
          |> Regex.scan(File.read!(@guide), capture: :all_but_first)
          |> List.flatten()

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered? true
    end
  end

  # with the test service, which the host below names, on the blob resource
  @source @blocks
          |> Enum.join("\n")
          |> String.replace(
            "  blob do\n  end\n",
            "  blob do\n  end\n\n  services do\n    service :test, {AshStorage.Service.Test, []}\n  end\n"
          )
          |> String.replace("MyApp.Repo", "AshStorage.TestRepo")
          |> String.replace("MyApp.", "#{inspect(__MODULE__)}.")

  Code.compile_string(@source)

  # The host the guide's attachment resource names, compiled after it
  defmodule Post do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.DatabaseGuideTest.Domain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage]

    postgres do
      table "posts"
      repo(AshStorage.TestRepo)
    end

    storage do
      service(:test)
      blob_resource(AshStorage.DatabaseGuideTest.StorageBlob)
      attachment_resource(AshStorage.DatabaseGuideTest.StorageAttachment)

      has_one_attached(:cover_image)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]
    end
  end

  alias __MODULE__.{StorageAttachment, StorageBlob}

  test "the guide's blob resource has its partial indexes" do
    indexes = AshPostgres.DataLayer.Info.custom_indexes(StorageBlob)

    assert Enum.map(indexes, &{&1.fields, &1.where}) == [
             {[:id], "state = 'purging'"},
             {[:id], "pending_analyzers"},
             {[:id], "variant_status IN ('pending', 'processing')"}
           ]
  end

  test "the guide's attachment resource has its index and its host reference" do
    assert [%{fields: [:blob_id]}] = AshPostgres.DataLayer.Info.custom_indexes(StorageAttachment)

    assert [%{relationship: :post, on_delete: :nilify}] =
             AshPostgres.DataLayer.Info.references(StorageAttachment)
  end

  test "the guide's resources work: attach, load and purge" do
    post = Ash.create!(Post, %{title: "guide"})
    {:ok, %{blob: blob}} = Operations.attach(post, :cover_image, "x", filename: "x.txt")

    assert Ash.load!(post, cover_image: :blob).cover_image.blob.id == blob.id
    assert {:ok, _} = Operations.purge(post, :cover_image)
  end

  describe "does not compile" do
    for {name, on_delete} <- [
          delete: ":delete",
          nilify: ":nilify",
          nilify_columns: "{:nilify, [:blob_id]}"
        ] do
      test "an attachment resource with `reference :blob, on_delete: #{on_delete}`" do
        error =
          compile_error("""
          defmodule AshStorage.DatabaseGuideTest.#{Macro.camelize(to_string(unquote(name)))}Attachment do
            use Ash.Resource,
              domain: AshStorage.DatabaseGuideTest.Domain,
              data_layer: AshPostgres.DataLayer,
              extensions: [AshStorage.AttachmentResource]

            postgres do
              table "storage_attachments"
              repo AshStorage.TestRepo

              references do
                reference :blob, on_delete: #{unquote(on_delete)}
              end
            end

            attachment do
              blob_resource AshStorage.Test.PgBlob
              host "x", AshStorage.DatabaseGuideTest.Post
            end

            attributes do
              uuid_primary_key :id
            end
          end
          """)

        assert error.path == [:postgres, :references, :blob]
        assert error.message =~ "on `reference :blob`"
        assert error.message =~ "Leave `on_delete` unset"
      end
    end

    test "a blob resource with `reference :source_blob, on_delete: :nilify`" do
      error =
        compile_error("""
        defmodule AshStorage.DatabaseGuideTest.NilifyBlob do
          use Ash.Resource,
            domain: AshStorage.DatabaseGuideTest.Domain,
            data_layer: AshPostgres.DataLayer,
            extensions: [AshStorage.BlobResource]

          postgres do
            table "storage_blobs"
            repo AshStorage.TestRepo

            references do
              reference :source_blob, on_delete: :nilify
            end
          end

          blob do
          end

          attributes do
            uuid_primary_key :id
          end
        end
        """)

      assert error.path == [:postgres, :references, :source_blob]

      assert error.message ==
               "AshStorage.DatabaseGuideTest.NilifyBlob sets `on_delete: :nilify` on " <>
                 "`reference :source_blob`. The database would then clear the reference of " <>
                 "the variants that point at a blob when the blob is deleted, and leave " <>
                 "their files in the service. Leave `on_delete` unset: the default refuses " <>
                 "to delete a blob that is still in use, and AshStorage removes those rows " <>
                 "itself before it deletes a blob. See the Database guide.\n"
    end
  end

  test "a reference that refuses the delete compiles" do
    Code.compile_string("""
    defmodule AshStorage.DatabaseGuideTest.RestrictBlob do
      use Ash.Resource,
        domain: AshStorage.DatabaseGuideTest.Domain,
        data_layer: AshPostgres.DataLayer,
        extensions: [AshStorage.BlobResource]

      postgres do
        table "storage_blobs"
        repo AshStorage.TestRepo

        references do
          reference :source_blob, on_delete: :restrict
        end
      end

      blob do
      end

      attributes do
        uuid_primary_key :id
      end
    end
    """)

    assert [%{on_delete: :restrict}] =
             AshPostgres.DataLayer.Info.references(AshStorage.DatabaseGuideTest.RestrictBlob)
  end

  describe "the default foreign keys refuse to delete" do
    # the purge job's own refusal is in purge_pg_test.exs
    test "a blob that an attachment uses" do
      post = Ash.create!(AshStorage.Test.PgPost, %{title: "used"})
      {:ok, %{blob: blob}} = Operations.attach(post, :documents, "x", filename: "x.txt")

      assert {:error, error} = Ash.destroy(blob, action: :destroy_blob)
      assert Exception.message(error) =~ "storage_attachments_blob_id_fkey"
      assert {:ok, _} = Ash.get(AshStorage.Test.PgBlob, blob.id)
    end

    test "a source blob that has a variant" do
      post = Ash.create!(AshStorage.Test.PgPost, %{title: "source"})

      {:ok, %{blob: source}} =
        Operations.attach(post, :cover_image, "x", filename: "x.txt", content_type: "text/plain")

      assert [_] = Ash.load!(source, :variants).variants
      {:ok, _} = Operations.detach(post, :cover_image)

      assert {:error, error} = Ash.destroy(source, action: :destroy_blob)
      assert Exception.message(error) =~ "would leave records behind"
      assert {:ok, _} = Ash.get(AshStorage.Test.PgBlob, source.id)
    end
  end

  defp compile_error(code) do
    assert_raise Spark.Error.DslError, fn ->
      ExUnit.CaptureIO.capture_io(:stderr, fn -> Code.compile_string(code) end)
    end
  end
end
