defmodule AshStorage.ChecksumTest do
  # The checksum names its algorithm; a value written before the tag is an
  # MD5 and behaves as it did, on every path that reads it
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [prepared_blob!: 2, signed_id: 3]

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
        assert Checksum.parse(value) == {:error, {:invalid_checksum, :unknown_algorithm, value}}
      end

      for value <- ["md5:", ":abc", 42] do
        assert Checksum.parse(value) == {:error, {:invalid_checksum, :malformed, value}}
      end
    end
  end

  test "tag/2, normalize/1, compute/2 and md5/1" do
    assert Checksum.tag(:md5, @md5) == "md5:" <> @md5
    assert Checksum.normalize(@md5) == {:ok, "md5:" <> @md5}
    assert Checksum.normalize("sha256:" <> @sha256) == {:ok, "sha256:" <> @sha256}
    assert Checksum.normalize("") == {:ok, nil}

    assert Checksum.normalize("crc32:x") ==
             {:error, {:invalid_checksum, :unknown_algorithm, "crc32:x"}}

    assert Checksum.compute(:md5, @data) == "md5:" <> @md5
    assert Checksum.compute(:sha256, @data) == "sha256:" <> @sha256
    assert Checksum.md5("md5:" <> @md5) == @md5
    assert Checksum.md5(@md5) == @md5
    assert Checksum.md5("sha256:" <> @sha256) == nil
    assert Checksum.md5(nil) == nil
  end

  # A service whose upload/3 returns the checksum it computed, bare as a
  # service written before the tag would, or one with a tag nobody reads
  defmodule ReportingService do
    @moduledoc false
    use AshStorage.Test.DelegatingService

    @impl true
    def upload(key, data, ctx) do
      :ok = AshStorage.Service.Test.upload(key, data, ctx)

      checksum =
        case ctx.service_opts[:report] do
          :bare -> data |> IO.iodata_to_binary() |> :erlang.md5() |> Base.encode64()
          :unknown -> "crc32:abcd"
        end

      {:ok, %{checksum: checksum}}
    end
  end

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [{"reported_post", AshStorage.ChecksumTest.ReportedPost}]
  end

  defmodule ReportedPost do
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
      attachment_resource(AshStorage.ChecksumTest.Storage.Attachment)

      has_one_attached(:bare, service: {AshStorage.ChecksumTest.ReportingService, report: :bare})

      has_one_attached(:unknown,
        service: {AshStorage.ChecksumTest.ReportingService, report: :unknown}
      )
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]
    end
  end

  describe "a checksum a service returns from upload/3" do
    test "is stored tagged when it is bare" do
      post = Ash.create!(ReportedPost, %{})
      {:ok, %{blob: blob}} = Operations.attach(post, :bare, @data, filename: "h.txt")
      assert blob.checksum == "md5:" <> @md5
    end

    test "fails the attach when it cannot be read" do
      post = Ash.create!(ReportedPost, %{})

      assert {:error, error} = Operations.attach(post, :unknown, @data, filename: "h.txt")
      assert Exception.message(error) =~ ~s({:invalid_checksum, :unknown_algorithm, "crc32:abcd"})
    end
  end

  # A blob row with `checksum`, and its file
  defp stored_blob(checksum, state \\ :stored) do
    key = "checksum/" <> AshStorage.generate_key()
    :ok = Store.upload(key, @data, Context.new([]))

    Ash.Seed.seed!(Blob, %{
      key: key,
      filename: "h.txt",
      content_type: "text/plain",
      byte_size: byte_size(@data),
      checksum: checksum,
      service_name: AshStorage.Service.Test,
      state: state
    })
  end

  defp tamper(blob), do: :ok = Store.upload(blob.key, "tampered", Context.new([]))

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

      assert Exception.message(error) =~ ~s({:invalid_checksum, :unknown_algorithm, "crc32:abcd"})
    end

    test "of a blob whose checksum cannot be read fails" do
      blob = stored_blob("crc32:abcd")

      assert Operations.download(blob) ==
               {:error, {:invalid_checksum, :unknown_algorithm, "crc32:abcd"}}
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
               AshStorage.VariantGenerator.generate(stored_blob(@md5), variant_def, target, scope)

      assert {:ok, "HELLO WORLD"} = Store.download(variant.key, [])
      assert "md5:" <> _ = variant.checksum

      tampered = stored_blob(@md5)
      tamper(tampered)

      assert {:error, %AshStorage.Error.ChecksumMismatch{}} =
               AshStorage.VariantGenerator.generate(tampered, variant_def, target, scope)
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
            checksum: unquote(declared)
          )

        blob = prepared_blob!(upload, Blob)

        assert blob.checksum == "md5:" <> @md5
        :ok = Store.upload(blob.key, @data, Context.new([]))

        assert {:ok, _} =
                 Ash.create!(Post, %{title: "p"})
                 |> Ash.Changeset.for_update(:attach_blob, %{
                   cover_image_blob_id: signed_id(blob, Post, :cover_image)
                 })
                 |> Ash.update()
      end
    end

    test "that is a SHA-256 is refused before the upload" do
      count = length(Ash.read!(Blob, action: :read_blobs))

      assert Operations.prepare_direct_upload(Post, :cover_image,
               filename: "h.txt",
               checksum: "sha256:" <> @sha256
             ) == {:error, :checksum_unverifiable}

      assert length(Ash.read!(Blob, action: :read_blobs)) == count
    end

    test "that is a SHA-256 on a pending row cannot be confirmed against the service" do
      blob = stored_blob("sha256:" <> @sha256, :pending)

      assert {:error, error} =
               Ash.create!(Post, %{title: "p"})
               |> Ash.Changeset.for_update(:attach_blob, %{
                 cover_image_blob_id: signed_id(blob, Post, :cover_image)
               })
               |> Ash.update()

      assert Exception.message(error) =~ "checksum_unverifiable"
    end

    test "that cannot be read is refused" do
      assert Operations.prepare_direct_upload(Post, :cover_image,
               filename: "h.txt",
               checksum: "crc32:abcd"
             ) == {:error, {:invalid_checksum, :unknown_algorithm, "crc32:abcd"}}
    end

    test "that is empty is stored as none" do
      {:ok, upload} =
        Operations.prepare_direct_upload(Post, :cover_image, filename: "h.txt", checksum: "")

      blob = prepared_blob!(upload, Blob)

      assert blob.checksum == nil
    end
  end
end
