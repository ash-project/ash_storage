defmodule AshStorage.UploadRulesTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers,
    only: [plug_upload: 2, plug_upload: 3, signed_id: 3, tmp_path: 1]

  alias AshStorage.Operations

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [{"rules_host", AshStorage.UploadRulesTest.Host}]
  end

  defmodule Host do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service :test
      blob_resource AshStorage.Test.Blob
      attachment_resource AshStorage.UploadRulesTest.Storage.Attachment

      has_one_attached :small, max_size: 10
      has_one_attached :kilo, max_size: {2, :kilobyte}
      has_many_attached :unlimited, max_size: :infinity
      has_one_attached :plain
      has_one_attached :images, content_types: ["image/png", "IMAGE/JPEG"]
      has_one_attached :both, max_size: 3, content_types: ["image/png"]
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]

      create :create_with_small do
        argument :small, :file, allow_nil?: true
        change attach_file(:small)
      end

      create :create_with_images do
        argument :images, :file, allow_nil?: true
        change attach_file(:images)
      end

      update :attach_images_blob do
        require_atomic? false
        argument :images_blob_id, :string, allow_nil?: true
        change attach_blob(:images, argument: :images_blob_id)
      end

      update :attach_small_blob do
        require_atomic? false
        argument :small_blob_id, :string, allow_nil?: true
        change attach_blob(:small, argument: :small_blob_id)
      end
    end
  end

  defp host!, do: Ash.create!(Host, %{})

  defp attachment(name) do
    {:ok, attachment} = AshStorage.Info.attachment(Host, name)
    attachment
  end

  defp store_count, do: :ets.info(AshStorage.Service.Test, :size)

  defp invalid_argument!(result) do
    assert {:error, %Ash.Error.Invalid{errors: errors}} = result
    assert [%Ash.Error.Changes.InvalidArgument{} = error] = errors
    error
  end

  describe "max_size" do
    test "takes bytes, {amount, unit} in steps of 1,000, and :infinity" do
      assert AshStorage.Info.max_size(attachment(:small)) == 10
      assert AshStorage.Info.max_size(attachment(:kilo)) == 2_000
      assert AshStorage.Info.max_size(attachment(:unlimited)) == :infinity

      for {value, bytes} <- [
            {{1, :byte}, 1},
            {{3, :megabyte}, 3_000_000},
            {{1, :gigabyte}, 1_000_000_000}
          ] do
        assert {:ok, ^bytes} = AshStorage.AttachmentDefinition.validate_max_size(value)
      end
    end

    test "refuses anything else when the resource compiles" do
      for value <- ["0", "-1", "{5, :mebibyte}", "{0, :megabyte}", "5.5", ":none", ~s("5MB")] do
        module = Module.concat(__MODULE__, "Bad#{System.unique_integer([:positive])}")

        error =
          assert_raise Spark.Error.DslError, fn ->
            Code.compile_string("""
            defmodule #{inspect(module)} do
              use Ash.Resource,
                domain: AshStorage.Test.OpenDomain,
                data_layer: Ash.DataLayer.Ets,
                extensions: [AshStorage]

              storage do
                service :test
                blob_resource AshStorage.Test.Blob
                attachment_resource AshStorage.UploadRulesTest.Storage.Attachment
                has_one_attached :file, max_size: #{value}
              end

              attributes do
                uuid_primary_key :id
              end
            end
            """)
          end

        assert Exception.message(error) =~ "max_size must be a positive integer of bytes"
      end
    end

    test "without a declaration the default is 50 MB" do
      assert AshStorage.Info.max_size(attachment(:plain)) == 50_000_000
    end

    test "the configured default is read each time" do
      on_exit(fn -> Application.delete_env(:ash_storage, :default_max_size) end)

      Application.put_env(:ash_storage, :default_max_size, {4, :byte})
      assert AshStorage.Info.max_size(attachment(:plain)) == 4

      assert {:error, _} =
               Operations.attach(host!(), :plain, "five!", filename: "a.txt")

      Application.put_env(:ash_storage, :default_max_size, :infinity)
      assert AshStorage.Info.max_size(attachment(:plain)) == :infinity
      assert {:ok, _} = Operations.attach(host!(), :plain, "five!", filename: "a.txt")

      # a declaration wins over the configuration
      assert AshStorage.Info.max_size(attachment(:small)) == 10
    end

    test "a configured default that is no size raises, naming the key" do
      on_exit(fn -> Application.delete_env(:ash_storage, :default_max_size) end)
      Application.put_env(:ash_storage, :default_max_size, "50MB")

      assert_raise ArgumentError, ~r/config :ash_storage, default_max_size: "50MB"/, fn ->
        AshStorage.Info.max_size(attachment(:plain))
      end
    end
  end

  describe "the size limit on attach" do
    test "a file at the limit is attached, one byte more is refused" do
      assert {:ok, %{blob: blob}} =
               Operations.attach(host!(), :small, String.duplicate("a", 10), filename: "a.txt")

      assert blob.byte_size == 10

      before = store_count()

      error =
        invalid_argument!(
          Operations.attach(host!(), :small, String.duplicate("a", 11), filename: "a.txt")
        )

      assert error.field == :io
      assert error.message == "must be at most %{max} bytes"
      assert error.vars == [rule: :max_size, max: 10, byte_size: 11]
      assert store_count() == before
    end

    test "the refusal writes no blob row" do
      before = Ash.read!(AshStorage.Test.Blob, action: :read_blobs, authorize?: false)
      _ = Operations.attach(host!(), :small, String.duplicate("a", 11), filename: "a.txt")
      assert Ash.read!(AshStorage.Test.Blob, action: :read_blobs, authorize?: false) == before
    end

    test "with {amount, unit} the limit is in steps of 1,000" do
      assert {:ok, _} =
               Operations.attach(host!(), :kilo, String.duplicate("a", 2_000), filename: "a")

      assert %{field: :io, vars: vars} =
               invalid_argument!(
                 Operations.attach(host!(), :kilo, String.duplicate("a", 2_001), filename: "a")
               )

      assert vars[:max] == 2_000
    end

    test ":infinity takes any size" do
      big = String.duplicate("a", 60_000_000)
      assert {:ok, %{blob: blob}} = Operations.attach(host!(), :unlimited, big, filename: "a")
      assert blob.byte_size == 60_000_000
    end

    test "a file argument over the limit is an error on that argument" do
      path = tmp_path("eleven.txt")
      File.write!(path, String.duplicate("a", 11))

      error =
        Host
        |> Ash.Changeset.for_create(:create_with_small, %{small: Ash.Type.File.from_path(path)})
        |> Ash.create()
        |> invalid_argument!()

      assert error.field == :small
      assert error.vars[:byte_size] == 11

      File.write!(path, String.duplicate("a", 10))

      assert {:ok, _} =
               Host
               |> Ash.Changeset.for_create(:create_with_small, %{
                 small: Ash.Type.File.from_path(path)
               })
               |> Ash.create()
    end

    test "a file with a path over the limit is refused without being read" do
      upload = plug_upload(String.duplicate("a", 11), "eleven.txt")
      # unreadable: a read would fail, so the refusal comes from its size alone
      File.chmod!(upload.path, 0o000)
      on_exit(fn -> File.chmod(upload.path, 0o600) end)
      before = store_count()

      error = invalid_argument!(Operations.attach(host!(), :small, upload, filename: "a.txt"))

      assert error.vars == [rule: :max_size, max: 10, byte_size: 11]
      assert store_count() == before
    end

    test "a stored blob over the limit is refused when attached by its signed id" do
      {:ok, %{blob: blob}} =
        Operations.attach(host!(), :unlimited, String.duplicate("a", 11), filename: "a")

      id = signed_id(blob, Host, :small)

      error =
        host!()
        |> Ash.Changeset.for_update(:attach_small_blob, %{small_blob_id: id})
        |> Ash.update()
        |> invalid_argument!()

      assert error.field == :small_blob_id
      assert error.vars == [rule: :max_size, max: 10, byte_size: 11]

      {:ok, %{blob: small}} =
        Operations.attach(host!(), :unlimited, String.duplicate("a", 10), filename: "a")

      assert {:ok, _} =
               host!()
               |> Ash.Changeset.for_update(:attach_small_blob, %{
                 small_blob_id: signed_id(small, Host, :small)
               })
               |> Ash.update()
    end

    test "the error holds no bytes and no filename" do
      error =
        invalid_argument!(
          Operations.attach(host!(), :small, "secret bytes", filename: "secret-name.txt")
        )

      refute inspect(error) =~ "secret"
    end
  end

  defp compile_attachment(options) do
    module = Module.concat(__MODULE__, "Bad#{System.unique_integer([:positive])}")

    assert_raise Spark.Error.DslError, fn ->
      Code.compile_string("""
      defmodule #{inspect(module)} do
        use Ash.Resource,
          domain: AshStorage.Test.OpenDomain,
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshStorage]

        storage do
          service :test
          blob_resource AshStorage.Test.Blob
          attachment_resource AshStorage.UploadRulesTest.Storage.Attachment
          has_one_attached :file, #{options}
        end

        attributes do
          uuid_primary_key :id
        end
      end
      """)
    end
  end

  describe "content_types" do
    test "is kept as lower-case media types" do
      assert attachment(:images).content_types == ["image/png", "image/jpeg"]
      assert attachment(:plain).content_types == nil
    end

    test "a wildcard is refused when the resource compiles, saying it is not supported" do
      for type <- ["image/*", "*/*"] do
        error = compile_attachment(~s(content_types: ["#{type}"]))
        assert Exception.message(error) =~ "content_types does not support wildcards"
      end
    end

    test "an empty list is refused when the resource compiles, saying what to write" do
      error = compile_attachment("content_types: []")
      assert Exception.message(error) =~ "content_types must list at least one media type"
      assert Exception.message(error) =~ "leave the option out to take any type"
    end

    test "anything but a list of type/subtype is refused when the resource compiles" do
      for value <- [~s(["png"]), ~s(["text/plain; charset=utf-8"]), ~s("image/png"), "[:png]"] do
        error = compile_attachment("content_types: #{value}")
        assert Exception.message(error) =~ "content_types must"
      end
    end

    test "a type is compared without case, spaces and parameters" do
      for type <- ["image/png", "Image/PNG", " image/jpeg ", "image/png; foo=bar"] do
        assert {:ok, _} =
                 Operations.attach(host!(), :images, "x", filename: "a", content_type: type)
      end
    end

    test "another type is refused, on each path, writing nothing" do
      before = store_count()

      error =
        invalid_argument!(
          Operations.attach(host!(), :images, "x", filename: "a", content_type: "text/html")
        )

      assert error.field == :io
      assert error.message == "must be one of the content types %{allowed}"

      assert error.vars == [
               rule: :content_types,
               allowed: "image/png, image/jpeg",
               content_type: "text/html"
             ]

      assert store_count() == before

      # a Plug.Upload declares its type, text/plain here
      file = plug_upload("<p>", "page.html")

      error =
        Host
        |> Ash.Changeset.for_create(:create_with_images, %{images: file})
        |> Ash.create()
        |> invalid_argument!()

      assert error.field == :images
      assert error.vars[:content_type] == "text/plain"
      assert store_count() == before
    end

    test "a stored blob of another type is refused when attached by its signed id" do
      {:ok, %{blob: blob}} =
        Operations.attach(host!(), :plain, "x", filename: "a", content_type: "text/plain")

      error =
        host!()
        |> Ash.Changeset.for_update(:attach_images_blob, %{
          images_blob_id: signed_id(blob, Host, :images)
        })
        |> Ash.update()
        |> invalid_argument!()

      assert error.field == :images_blob_id
      assert error.vars[:rule] == :content_types
    end

    test "a stored blob without a type is application/octet-stream to the rule" do
      {:ok, %{blob: blob}} =
        Operations.attach(host!(), :plain, "x", filename: "a", content_type: "image/png")

      blob = Ash.Seed.update!(blob, %{content_type: nil})
      assert blob.content_type == nil

      error =
        host!()
        |> Ash.Changeset.for_update(:attach_images_blob, %{
          images_blob_id: signed_id(blob, Host, :images)
        })
        |> Ash.update()
        |> invalid_argument!()

      assert error.vars[:rule] == :content_types
      assert error.vars[:content_type] == "application/octet-stream"
    end

    test "attach/4 reads no type from a Plug.Upload; the guide's example passes it" do
      upload = plug_upload("png", "a.png", "image/png")

      # without :content_type the file is application/octet-stream
      error = invalid_argument!(Operations.attach(host!(), :images, upload, filename: "a.png"))
      assert error.vars[:content_type] == "application/octet-stream"

      # as the upload rules guide's example calls it
      result =
        Operations.attach(host!(), :images, upload,
          filename: upload.filename,
          content_type: upload.content_type
        )

      assert {:ok, %{blob: %{content_type: "image/png"}}} = result

      html = plug_upload("<p>", "a.html", "text/html")

      assert {:error,
              %Ash.Error.Invalid{errors: [%Ash.Error.Changes.InvalidArgument{vars: vars}]}} =
               Operations.attach(host!(), :images, html,
                 filename: html.filename,
                 content_type: html.content_type
               )

      assert vars[:rule] == :content_types
    end

    test "a file argument takes the type of its Plug.Upload" do
      file = plug_upload("png", "a.png", "image/png")

      assert {:ok, _} =
               Host
               |> Ash.Changeset.for_create(:create_with_images, %{images: file})
               |> Ash.create()
    end

    test "an attachment without content_types takes any type" do
      for type <- ["text/html", "application/x-anything", "nonsense"] do
        assert {:ok, _} =
                 Operations.attach(host!(), :plain, "x", filename: "a", content_type: type)
      end
    end

    test "with both rules broken the size is reported" do
      error =
        invalid_argument!(
          Operations.attach(host!(), :both, "four", filename: "a", content_type: "text/html")
        )

      assert error.vars[:rule] == :max_size
    end
  end
end
