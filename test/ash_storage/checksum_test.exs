defmodule AshStorage.ChecksumTest do
  # The checksum names its algorithm; a value written before the tag is an
  # MD5 and behaves as it did, on every path that reads it
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [prepared_blob!: 2, signed_id: 3, source: 1, tmp_path: 1]

  alias AshStorage.Checksum
  alias AshStorage.Operations
  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.{Blob, Post}

  @data "hello world"
  @md5 @data |> :erlang.md5() |> Base.encode64()
  @sha256 :sha256 |> :crypto.hash(@data) |> Base.encode64()

  describe "parse/1" do
    test "reads both tags, a bare value as MD5, and nothing" do
      assert Checksum.parse("md5:" <> @md5) == {:ok, {:md5, @md5}}
      assert Checksum.parse("sha256:" <> @sha256) == {:ok, {:sha256, @sha256}}
      assert Checksum.parse(@md5) == {:ok, {:md5, @md5}}
      assert Checksum.parse(nil) == {:ok, nil}
      assert Checksum.parse("") == {:ok, nil}
    end

    test "refuses an unknown tag, an empty value and a value that is not a string" do
      for value <- ["crc32:abc", "SHA256:abc"] do
        assert {:error, %AshStorage.Error.Invalid{reason: :unknown_checksum_algorithm} = error} =
                 Checksum.parse(value)

        refute inspect(error) =~ value
      end

      for value <- ["md5:", ":abc", 42] do
        assert {:error, %AshStorage.Error.Invalid{reason: :malformed_checksum}} =
                 Checksum.parse(value)
      end
    end
  end

  test "tag/2, normalize/1, compute/2 and md5/1" do
    assert Checksum.tag(:md5, @md5) == "md5:" <> @md5
    assert Checksum.normalize(@md5) == {:ok, "md5:" <> @md5}
    assert Checksum.normalize("sha256:" <> @sha256) == {:ok, "sha256:" <> @sha256}
    assert Checksum.normalize("") == {:ok, nil}

    assert {:error, %AshStorage.Error.Invalid{reason: :unknown_checksum_algorithm}} =
             Checksum.normalize("crc32:x")

    assert Checksum.compute(:md5, @data) == "md5:" <> @md5
    assert Checksum.compute(:sha256, @data) == "sha256:" <> @sha256
    assert Checksum.md5("md5:" <> @md5) == @md5
    assert Checksum.md5(@md5) == @md5
    assert Checksum.md5("sha256:" <> @sha256) == nil
    assert Checksum.md5(nil) == nil
  end

  # A blob row with `checksum`, and its file
  defp stored_blob(checksum, state \\ :stored) do
    key = "checksum/" <> AshStorage.generate_key()
    {:ok, _} = Store.upload(key, source(@data), Context.new([]))

    Ash.Seed.seed!(Blob, %{
      key: key,
      filename: "h.txt",
      content_type: "text/plain",
      byte_size: byte_size(@data),
      checksum: checksum,
      service_name: "test",
      state: state
    })
  end

  defp tamper(blob), do: {:ok, _} = Store.upload(blob.key, source("tampered"), Context.new([]))

  describe "a download" do
    for {label, checksum} <- [
          {"a bare MD5 (a row written before the tag)", @md5},
          {"a SHA-256", "sha256:" <> @sha256}
        ] do
      test "verifies #{label}" do
        blob = stored_blob(unquote(checksum))
        assert Operations.download(blob) == {:ok, @data}

        tamper(blob)

        assert {:error, %AshStorage.Error.ChecksumMismatch{operation: :download, key: key}} =
                 Operations.download(blob)

        assert key == blob.key
      end
    end

    test "at confirmation fails for a checksum that cannot be read" do
      blob = stored_blob("crc32:abcd", :pending)

      assert {:error, error} =
               Ash.create!(Post, %{title: "p"})
               |> Ash.Changeset.for_update(:attach_blob, %{
                 cover_image_blob_id: signed_id(blob, Post, :cover_image)
               })
               |> Ash.update()

      assert Exception.message(error) =~ ":unknown_checksum_algorithm"
      refute Exception.message(error) =~ "crc32:abcd"
    end

    test "of a blob whose checksum cannot be read fails" do
      blob = stored_blob("crc32:abcd")

      assert {:error, %AshStorage.Error.Invalid{} = error} = Operations.download(blob)
      assert error.reason == :unknown_checksum_algorithm
      assert error.operation == :download
      assert error.key == blob.key
      refute inspect(error) =~ "crc32:abcd"
    end
  end

  describe "a new blob" do
    test "has the SHA-256 the library computed, and a download is verified against it" do
      post = Ash.create!(Post, %{title: "p"})

      {:ok, %{blob: blob}} =
        Operations.attach(post, :cover_image, @data,
          filename: "h.txt",
          content_type: "text/plain"
        )

      assert blob.checksum == "sha256:" <> @sha256
      assert Operations.download(blob) == {:ok, @data}

      tamper(blob)

      assert {:error, %AshStorage.Error.ChecksumMismatch{algorithm: :sha256, expected: @sha256}} =
               Operations.download(blob)
    end

    test "that adopts a stored blob confirms it without a checksum to compare" do
      post = Ash.create!(Post, %{title: "p"})
      {:ok, %{blob: blob}} = Operations.attach(post, :cover_image, @data, filename: "h.txt")

      # the service reports an MD5, which a SHA-256 cannot be compared with
      assert {:ok, _} =
               Ash.create!(Post, %{title: "q"})
               |> Ash.Changeset.for_update(:attach_blob, %{
                 cover_image_blob_id: signed_id(blob, Post, :cover_image)
               })
               |> Ash.update()
    end
  end

  # Its service refuses an upload whose bytes are not those of the source's
  # SHA-256, as S3 does
  describe "a service that verifies the source" do
    alias AshStorage.Test.ChecksumVerifyingPost

    test "takes a file argument's file from disk" do
      path = tmp_path("checksum_attach_file.txt")
      File.write!(path, @data)

      post =
        ChecksumVerifyingPost
        |> Ash.Changeset.for_create(:create_with_image, %{
          title: "with image",
          cover_image: Ash.Type.File.from_path(path)
        })
        |> Ash.create!()

      blob = Ash.load!(post, cover_image: :blob).cover_image.blob
      assert blob.checksum == "sha256:" <> @sha256
      assert {:ok, @data} = Store.download(blob.key, [])
    end

    test "takes an eager variant, whose row has the SHA-256 of its bytes" do
      post = Ash.create!(ChecksumVerifyingPost, %{title: "p"})

      {:ok, %{blob: blob}} =
        Operations.attach(post, :document, @data, filename: "d.txt", content_type: "text/plain")

      assert [variant] = Ash.load!(blob, :variants).variants
      assert variant.checksum == Checksum.compute(:sha256, "HELLO WORLD")
      assert {:ok, "HELLO WORLD"} = Store.download(variant.key, [])
    end
  end

  # A service that takes direct uploads and does not grant
  # `:logical_checksum`, telling the test process what each upload got
  defmodule NoChecksumService do
    @moduledoc false
    use AshStorage.Test.DelegatingService

    @impl true
    def capabilities(_ctx), do: [:direct_upload]

    @impl true
    def upload(key, source, ctx) do
      send(self(), {:uploaded, key, source.checksum})
      AshStorage.Service.Test.upload(key, source, ctx)
    end
  end

  defmodule NoChecksumStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.ChecksumTest.NoChecksumPost,
      services: [
        plain: {AshStorage.ChecksumTest.NoChecksumService, []},
        checked: {AshStorage.Service.Test, []},
        mirrored: {AshStorage.Service.Mirror, primary: :checked, mirrors: [:plain]}
      ]
  end

  defmodule NoChecksumPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:plain)
      attachment_resource(AshStorage.ChecksumTest.NoChecksumStorage.Attachment)

      has_one_attached :doc do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end

      has_one_attached(:mirrored_doc, service: :mirrored)
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]

      update :set_doc_blob do
        require_atomic? false
        argument :doc_blob_id, :string, allow_nil?: true

        change attach_blob(:doc, argument: :doc_blob_id)
      end
    end
  end

  describe "a service that does not grant :logical_checksum" do
    alias AshStorage.ChecksumTest.{NoChecksumPost, NoChecksumStorage}

    defp read_blob(blob),
      do: Ash.get!(NoChecksumStorage.Blob, blob.id, action: :read_blobs, authorize?: false)

    test "gets the SHA-256 in the source, and the row and the variant's hold none" do
      post = Ash.create!(NoChecksumPost, %{})

      {:ok, %{blob: blob}} =
        Operations.attach(post, :doc, @data, filename: "h.txt", content_type: "text/plain")

      key = blob.key
      assert_received {:uploaded, ^key, {:sha256, @sha256}}
      assert read_blob(blob).checksum == nil

      [variant] = Ash.load!(read_blob(blob), :variants, authorize?: false).variants
      variant_key = variant.key
      assert_received {:uploaded, ^variant_key, {:sha256, _}}
      assert variant.checksum == nil
    end

    test "has its downloads not verified by the library" do
      post = Ash.create!(NoChecksumPost, %{})
      {:ok, %{blob: blob}} = Operations.attach(post, :doc, @data, filename: "h.txt")

      tamper(blob)

      assert Operations.download(read_blob(blob)) == {:ok, "tampered"}
    end

    test "checks a direct upload's declared checksum at confirmation, and keeps none" do
      prepare = fn ->
        {:ok, upload} =
          Operations.prepare_direct_upload(NoChecksumPost, :doc,
            filename: "h.txt",
            byte_size: byte_size(@data),
            checksum: "md5:" <> @md5
          )

        prepared_blob!(upload, NoChecksumStorage.Blob)
      end

      attach = fn blob ->
        NoChecksumPost
        |> Ash.create!(%{})
        |> Ash.Changeset.for_update(:set_doc_blob, %{
          doc_blob_id: signed_id(blob, NoChecksumPost, :doc)
        })
        |> Ash.update()
      end

      # other bytes of the declared size
      blob = prepare.()
      {:ok, _} = Store.upload(blob.key, source("HELLO WORLD"), Context.new([]))

      assert {:error, error} = attach.(blob)
      assert Exception.message(error) =~ "checksum"
      refute Store.exists?(blob.key)

      blob = prepare.()
      {:ok, _} = Store.upload(blob.key, source(@data), Context.new([]))
      assert {:ok, _} = attach.(blob)
      assert read_blob(blob).checksum == nil
    end

    test "fills in none from the service at confirmation" do
      {:ok, upload} =
        Operations.prepare_direct_upload(NoChecksumPost, :doc,
          filename: "h.txt",
          byte_size: byte_size(@data)
        )

      blob = prepared_blob!(upload, NoChecksumStorage.Blob)
      {:ok, _} = Store.upload(blob.key, source(@data), Context.new([]))

      assert {:ok, _} =
               NoChecksumPost
               |> Ash.create!(%{})
               |> Ash.Changeset.for_update(:set_doc_blob, %{
                 doc_blob_id: signed_id(blob, NoChecksumPost, :doc)
               })
               |> Ash.update()

      assert read_blob(blob).state == :stored
      assert read_blob(blob).checksum == nil
    end

    test "as a child of a Mirror, takes the grant from the Mirror" do
      post = Ash.create!(NoChecksumPost, %{})
      {:ok, %{blob: blob}} = Operations.attach(post, :mirrored_doc, @data, filename: "h.txt")

      assert read_blob(blob).checksum == nil
    end
  end

  defmodule ReportingService do
    @moduledoc false
    # head/2 reports the checksum the test puts in the process
    use AshStorage.Test.DelegatingService

    @impl true
    def head(key, ctx) do
      with {:ok, head} <- AshStorage.Service.Test.head(key, ctx) do
        {:ok, %{head | checksum: Process.get(:reported_checksum)}}
      end
    end
  end

  defmodule ReportingStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.ChecksumTest.ReportingPost,
      services: [reporting: {AshStorage.ChecksumTest.ReportingService, []}]
  end

  defmodule ReportingPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:reporting)
      attachment_resource(AshStorage.ChecksumTest.ReportingStorage.Attachment)

      has_one_attached(:doc)
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]

      update :set_doc_blob do
        require_atomic? false
        argument :doc_blob_id, :string, allow_nil?: true

        change attach_blob(:doc, argument: :doc_blob_id)
      end
    end
  end

  describe "the confirmation of a direct upload" do
    alias AshStorage.ChecksumTest.{ReportingPost, ReportingStorage}

    @other :sha256 |> :crypto.hash("other") |> Base.encode64()

    # a row in `state` declaring `declared`, its file in place, and the
    # service reporting `reported`
    defp confirm(declared, reported, state \\ :pending) do
      key = "checksum/" <> AshStorage.generate_key()
      {:ok, _} = Store.upload(key, source(@data), Context.new([]))
      Process.put(:reported_checksum, reported)

      blob =
        Ash.Seed.seed!(ReportingStorage.Blob, %{
          key: key,
          filename: "h.txt",
          content_type: "text/plain",
          byte_size: byte_size(@data),
          checksum: declared,
          service_name: "reporting",
          state: state
        })

      result =
        ReportingPost
        |> Ash.create!(%{})
        |> Ash.Changeset.for_update(:set_doc_blob, %{
          doc_blob_id: signed_id(blob, ReportingPost, :doc)
        })
        |> Ash.update()

      row =
        case Ash.get(ReportingStorage.Blob, blob.id, action: :read_blobs, authorize?: false) do
          {:ok, row} -> row
          {:error, _} -> nil
        end

      {result, row}
    end

    test "stores the blob with no checksum when neither declares one" do
      assert {{:ok, _}, %{state: :stored, checksum: nil}} = confirm(nil, nil)
    end

    test "stores the service's checksum, tagged, when none was declared" do
      for {reported, stored} <- [
            {{:sha256, @sha256}, "sha256:" <> @sha256},
            {{:md5, @md5}, "md5:" <> @md5}
          ] do
        assert {{:ok, _}, %{state: :stored, checksum: ^stored}} = confirm(nil, reported)
      end
    end

    test "stores the blob when the service reports the declared checksum" do
      assert {{:ok, _}, %{state: :stored}} = confirm("sha256:" <> @sha256, {:sha256, @sha256})
    end

    test "is a mismatch when the service reports another value in the same algorithm" do
      assert {{:error, error}, %{state: :pending}} =
               confirm("sha256:" <> @sha256, {:sha256, @other})

      assert Store.list_keys() == []

      assert %Ash.Error.Invalid{
               errors: [
                 %AshStorage.Error.ChecksumMismatch{
                   algorithm: :sha256,
                   expected: @sha256,
                   actual: @other
                 }
               ]
             } = error
    end

    test "is a mismatch when the service reports another algorithm, or none" do
      for reported <- [{:md5, @md5}, nil] do
        assert {{:error, error}, %{state: :pending}} = confirm("sha256:" <> @sha256, reported)
        assert Store.list_keys() == []

        assert %Ash.Error.Invalid{
                 errors: [
                   %AshStorage.Error.ChecksumMismatch{
                     algorithm: :sha256,
                     expected: @sha256,
                     actual: nil
                   }
                 ]
               } = error
      end
    end

    test "of a stored blob adopted by a second record compares in the same algorithm" do
      assert {{:ok, _}, %{state: :stored}} =
               confirm("sha256:" <> @sha256, {:sha256, @sha256}, :stored)

      # the file was replaced since it was stored
      assert {{:error, error}, %{state: :stored}} =
               confirm("sha256:" <> @sha256, {:sha256, @other}, :stored)

      assert %Ash.Error.Invalid{errors: [%AshStorage.Error.ChecksumMismatch{actual: @other}]} =
               error
    end

    test "of a stored blob adopted by a second record passes in another algorithm, or none" do
      for {declared, reported} <- [
            {"sha256:" <> @sha256, {:md5, @md5}},
            {"sha256:" <> @sha256, nil},
            {"md5:" <> @md5, {:sha256, @sha256}},
            {"md5:" <> @md5, nil},
            # a bare MD5, written before the tag
            {@md5, {:sha256, @sha256}}
          ] do
        assert {{:ok, _}, %{state: :stored, checksum: ^declared}} =
                 confirm(declared, reported, :stored)
      end
    end
  end

  describe "a stored blob on Disk" do
    @describetag :tmp_dir

    setup %{tmp_dir: root} do
      Application.put_env(:ash_storage, Blob,
        services: [configurable: {AshStorage.Service.Disk, root: root, base_url: "/files"}]
      )

      on_exit(fn -> Application.delete_env(:ash_storage, Blob) end)
      %{root: root}
    end

    defp disk_blob!(root, checksum) do
      key = AshStorage.generate_key()
      File.write!(Path.join(root, key), @data)

      Ash.Seed.seed!(Blob, %{
        key: key,
        filename: "h.txt",
        content_type: "text/plain",
        byte_size: byte_size(@data),
        checksum: checksum,
        service_name: "configurable",
        state: :stored
      })
    end

    defp adopt(blob) do
      AshStorage.Test.ConfigurablePost
      |> Ash.create!(%{title: "second"})
      |> Ash.Changeset.for_update(:attach_avatar_blob, %{
        avatar_blob_id: signed_id(blob, AshStorage.Test.ConfigurablePost, :avatar)
      })
      |> Ash.update()
    end

    test "written before the upgrade with an MD5 is adopted by a second record", %{root: root} do
      for checksum <- ["md5:" <> @md5, @md5] do
        blob = disk_blob!(root, checksum)
        assert {:ok, _} = adopt(blob)
        assert %{state: :stored, checksum: ^checksum} = Ash.get!(Blob, blob.id)
      end
    end

    test "with a SHA-256 is refused when its file was replaced", %{root: root} do
      blob = disk_blob!(root, "sha256:" <> @sha256)
      File.write!(Path.join(root, blob.key), "replaced")

      assert {:error, error} = adopt(blob)
      assert Exception.message(error) =~ "checksum"
      assert {:ok, _} = adopt(disk_blob!(root, "sha256:" <> @sha256))
    end
  end

  describe "a row written before the tag" do
    test "is confirmed by the attach that adopts it" do
      blob = stored_blob(@md5, :pending)
      post = Ash.create!(Post, %{title: "p"})

      assert {:ok, _} =
               post
               |> Ash.Changeset.for_update(:attach_blob, %{
                 cover_image_blob_id: signed_id(blob, Post, :cover_image)
               })
               |> Ash.update()

      assert Ash.get!(Blob, blob.id).state == :stored
    end

    test "is refused when its declared MD5 does not match the file" do
      blob = stored_blob(@md5, :pending)
      tamper(blob)
      post = Ash.create!(Post, %{title: "p"})

      assert {:error, error} =
               post
               |> Ash.Changeset.for_update(:attach_blob, %{
                 cover_image_blob_id: signed_id(blob, Post, :cover_image)
               })
               |> Ash.update()

      assert %Ash.Error.Invalid{errors: [%AshStorage.Error.ChecksumMismatch{algorithm: :md5}]} =
               error

      assert Exception.message(error) =~ "the md5 checksum of the file does not match"
      refute Store.exists?(blob.key)
      assert %{state: :pending} = Ash.get!(Blob, blob.id, action: :read_blobs, authorize?: false)
    end

    test "is analyzed after a verified download, and not when the file changed" do
      analyzers = AshStorage.Test.Helpers.pending_analyzers([:test_analyzer])
      key = "test_analyzer"

      # the analyzer is declared by the attachment that holds the blob
      post = Ash.create!(AshStorage.Test.AnalyzablePost, %{title: "p"})

      blob = AshStorage.Test.Helpers.put_analyzers!(stored_blob(@md5), analyzers)
      AshStorage.Test.Helpers.link!(blob, post, :document)
      assert {:ok, analyzed} = Operations.run_analyzer(blob, :test_analyzer)
      assert analyzed.ash_storage["analyzers"][key]["status"] == "complete"

      tampered = AshStorage.Test.Helpers.put_analyzers!(stored_blob(@md5), analyzers)
      AshStorage.Test.Helpers.link!(tampered, post, :document)
      tamper(tampered)

      result = Operations.run_analyzer(tampered, :test_analyzer)

      refute match?(
               {:ok, %{ash_storage: %{"analyzers" => %{^key => %{"status" => "complete"}}}}},
               result
             )
    end

    test "gets a variant from a verified download, and none when the file changed" do
      {:ok, target} = AshStorage.Pipeline.resolve(AshStorage.Test.VariantPost, :document)
      variant_def = Enum.find(target.attachment.variants, &(&1.name == :uppercase))
      scope = %AshStorage.Pipeline.Scope{}

      assert {:ok, variant} =
               AshStorage.VariantGenerator.generate(
                 stored_blob(@md5),
                 variant_def,
                 target,
                 scope,
                 :request
               )

      assert {:ok, "HELLO WORLD"} = Store.download(variant.key, [])
      assert "sha256:" <> _ = variant.checksum

      tampered = stored_blob(@md5)
      tamper(tampered)

      assert {:error, %AshStorage.Error.ChecksumMismatch{}} =
               AshStorage.VariantGenerator.generate(
                 tampered,
                 variant_def,
                 target,
                 scope,
                 :request
               )
    end

    test "is purged like any other" do
      blob = stored_blob(@md5, :pending)
      post = Ash.create!(Post, %{title: "p"})

      {:ok, post} =
        post
        |> Ash.Changeset.for_update(:attach_blob, %{
          cover_image_blob_id: signed_id(blob, Post, :cover_image)
        })
        |> Ash.update()

      assert {:ok, [_]} = Operations.purge(post, :cover_image)
      refute Store.exists?(blob.key)
    end
  end

  describe "a direct upload's declared checksum" do
    for {label, declared} <- [{"bare", @md5}, {"tagged", "md5:" <> @md5}] do
      test "is stored tagged when #{label}, and confirmed" do
        {:ok, upload} =
          Operations.prepare_direct_upload(Post, :cover_image,
            filename: "h.txt",
            byte_size: byte_size(@data),
            checksum: unquote(declared)
          )

        blob = prepared_blob!(upload, Blob)

        assert blob.checksum == "md5:" <> @md5
        :ok = Store.put_direct(upload, @data)

        assert {:ok, _} =
                 Ash.create!(Post, %{title: "p"})
                 |> Ash.Changeset.for_update(:attach_blob, %{
                   cover_image_blob_id: signed_id(blob, Post, :cover_image)
                 })
                 |> Ash.update()
      end
    end

    test "that is a SHA-256 is accepted where the target verifies one, and confirmed" do
      {:ok, upload} =
        Operations.prepare_direct_upload(Post, :cover_image,
          filename: "h.txt",
          byte_size: byte_size(@data),
          checksum: "sha256:" <> @sha256
        )

      assert upload.headers["x-checksum-sha256"] == @sha256
      blob = prepared_blob!(upload, Blob)
      assert blob.checksum == "sha256:" <> @sha256
      :ok = Store.put_direct(upload, @data)

      assert {:ok, _} =
               Ash.create!(Post, %{title: "p"})
               |> Ash.Changeset.for_update(:attach_blob, %{
                 cover_image_blob_id: signed_id(blob, Post, :cover_image)
               })
               |> Ash.update()

      assert Ash.get!(Blob, blob.id, action: :read_blobs).checksum == "sha256:" <> @sha256
    end

    test "that is a SHA-256 on a pending row is a mismatch against a service that reports an MD5" do
      blob = stored_blob("sha256:" <> @sha256, :pending)

      assert {:error, error} =
               Ash.create!(Post, %{title: "p"})
               |> Ash.Changeset.for_update(:attach_blob, %{
                 cover_image_blob_id: signed_id(blob, Post, :cover_image)
               })
               |> Ash.update()

      assert %Ash.Error.Invalid{
               errors: [%AshStorage.Error.ChecksumMismatch{algorithm: :sha256, actual: nil}]
             } = error

      refute Store.exists?(blob.key)
    end

    test "that cannot be read is refused" do
      assert {:error, %AshStorage.Error.Invalid{reason: :unknown_checksum_algorithm} = error} =
               Operations.prepare_direct_upload(Post, :cover_image,
                 filename: "h.txt",
                 byte_size: 5,
                 checksum: "crc32:abcd"
               )

      refute inspect(error) =~ "crc32:abcd"
    end

    test "that is empty is stored as none" do
      {:ok, upload} =
        Operations.prepare_direct_upload(Post, :cover_image,
          filename: "h.txt",
          byte_size: 5,
          checksum: ""
        )

      blob = prepared_blob!(upload, Blob)

      assert blob.checksum == nil
    end
  end
end
