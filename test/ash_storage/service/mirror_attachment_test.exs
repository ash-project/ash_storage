defmodule AshStorage.Service.MirrorAttachmentTest do
  use AshStorage.StorageCase, async: false

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: TestService
  alias AshStorage.Test.ConfigurablePost

  # A polymorphic attachment resource for the host of this file
  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [{"mirrored_post", AshStorage.Service.MirrorAttachmentTest.MirroredPost}]
  end

  # A host whose mirrored attachment has an analyzer and variants
  defmodule MirroredPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:mirrored)
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.Service.MirrorAttachmentTest.Storage.Attachment)

      # `:upper` is generated on demand, which needs the application to
      # serve the attachment; the tests generate it with `ensure_variant/4`
      has_one_attached :doc do
        serve_through(:app)
        analyzer(AshStorage.Test.TestAnalyzer)
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :on_demand)
        variant(:eager_upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  @mirrored_a :mirror_integration_primary
  @mirrored_b :mirror_integration_secondary

  @legacy_a :legacy_mirror_a
  @legacy_b :legacy_mirror_b

  @docs_primary :documents_mirror_a
  @docs_secondary :documents_mirror_b

  @all_named [
    @mirrored_a,
    @mirrored_b,
    @legacy_a,
    @legacy_b,
    @docs_primary,
    @docs_secondary
  ]

  @opts [filename: "doc.txt", content_type: "text/plain"]

  setup do
    TestService.start()

    for name <- @all_named do
      TestService.start(name: name)
      TestService.reset!(name: name)
    end

    :ok
  end

  describe "has_one_attached on a Mirror (:mirrored_avatar)" do
    test "attach fans the upload out to the primary and every mirror" do
      post = create_post("mirrored-attach")

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :mirrored_avatar, "mirrored payload", @opts)

      assert {:ok, "mirrored payload"} = TestService.download(blob.key, [])
      assert {:ok, "mirrored payload"} = TestService.download(blob.key, name: @mirrored_a)
      assert {:ok, "mirrored payload"} = TestService.download(blob.key, name: @mirrored_b)

      # the other Mirror's tables are isolated from this attachment
      refute TestService.exists?(blob.key, name: @legacy_a)
      refute TestService.exists?(blob.key, name: @legacy_b)
    end

    test "purge fans the delete out to every backend" do
      post = create_post("mirrored-purge")

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :mirrored_avatar, "soon to be deleted", @opts)

      {:ok, _} = AshStorage.Operations.purge(post, :mirrored_avatar)

      refute TestService.exists?(blob.key, [])
      refute TestService.exists?(blob.key, name: @mirrored_a)
      refute TestService.exists?(blob.key, name: @mirrored_b)
    end

    test "a purge that starts from the row reaches every backend" do
      post = create_post("mirrored-purge-marked")

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :mirrored_avatar, "purged from the row", @opts)

      assert blob.service_name == "mirrored"
      {:ok, _} = AshStorage.Operations.detach(post, :mirrored_avatar)
      Ash.Seed.update!(blob, %{state: :purging})

      assert {:ok, %{purged: 1, errors: []}} =
               AshStorage.Operations.purge_marked(AshStorage.Test.Blob)

      refute TestService.exists?(blob.key, [])
      refute TestService.exists?(blob.key, name: @mirrored_a)
      refute TestService.exists?(blob.key, name: @mirrored_b)
    end
  end

  describe "has_one_attached on another Mirror (:legacy_mirror_avatar)" do
    test "attach fans the upload out to the primary and every mirror" do
      post = create_post("legacy-attach")

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :legacy_mirror_avatar, "explicit payload", @opts)

      assert {:ok, "explicit payload"} = TestService.download(blob.key, [])
      assert {:ok, "explicit payload"} = TestService.download(blob.key, name: @legacy_a)
      assert {:ok, "explicit payload"} = TestService.download(blob.key, name: @legacy_b)

      # the other Mirror's tables are isolated from this attachment
      refute TestService.exists?(blob.key, name: @mirrored_a)
      refute TestService.exists?(blob.key, name: @mirrored_b)
    end

    test "purge fans the delete out to every backend" do
      post = create_post("legacy-purge")

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(
          post,
          :legacy_mirror_avatar,
          "soon to be deleted",
          @opts
        )

      {:ok, _} = AshStorage.Operations.purge(post, :legacy_mirror_avatar)

      refute TestService.exists?(blob.key, [])
      refute TestService.exists?(blob.key, name: @legacy_a)
      refute TestService.exists?(blob.key, name: @legacy_b)
    end

    test "the bare :avatar attachment still writes only to the default backend" do
      post = create_post("isolation")

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :avatar, "plain payload", @opts)

      assert {:ok, "plain payload"} = TestService.download(blob.key, [])

      for name <- @all_named do
        refute TestService.exists?(blob.key, name: name),
               "expected :avatar to skip mirror table #{inspect(name)}"
      end
    end
  end

  describe "has_many_attached on a Mirror (:mirrored_documents)" do
    test "each attached document fans out to the primary and every mirror" do
      post = create_post("docs-attach")

      {:ok, %{blob: blob_one}} =
        AshStorage.Operations.attach(post, :mirrored_documents, "doc one", @opts)

      {:ok, %{blob: blob_two}} =
        AshStorage.Operations.attach(post, :mirrored_documents, "doc two", @opts)

      for {blob, payload} <- [{blob_one, "doc one"}, {blob_two, "doc two"}] do
        assert {:ok, ^payload} = TestService.download(blob.key, [])
        assert {:ok, ^payload} = TestService.download(blob.key, name: @docs_primary)
        assert {:ok, ^payload} = TestService.download(blob.key, name: @docs_secondary)
      end
    end

    test "purge :all removes every attached document from every backend" do
      post = create_post("docs-purge")

      {:ok, %{blob: blob_one}} =
        AshStorage.Operations.attach(post, :mirrored_documents, "doc one", @opts)

      {:ok, %{blob: blob_two}} =
        AshStorage.Operations.attach(post, :mirrored_documents, "doc two", @opts)

      {:ok, _} = AshStorage.Operations.purge(post, :mirrored_documents, all: true)

      for blob <- [blob_one, blob_two], name <- [nil, @docs_primary, @docs_secondary] do
        opts = if name, do: [name: name], else: []

        refute TestService.exists?(blob.key, opts),
               "blob #{blob.key} should be gone from #{inspect(name)}"
      end
    end
  end

  describe "a mirrored blob's row" do
    # Every copy of `key`: the primary's and each mirror's
    defp copies(key) do
      for name <- [nil, @mirrored_a, @mirrored_b],
          TestService.exists?(key, if(name, do: [name: name], else: [])),
          do: name
    end

    defp mirrored!(content) do
      post = Ash.create!(MirroredPost, %{})

      {:ok, %{blob: blob}} =
        Operations.attach(post, :doc, content, filename: "doc.txt", content_type: "text/plain")

      %{post: post, blob: blob}
    end

    test "a download that starts from the row falls through to a mirror" do
      %{blob: blob} = mirrored!("from the row")
      assert blob.service_name == "mirrored"
      assert {:ok, "from the row"} = Operations.download(blob)

      :ok = TestService.delete(blob.key, AshStorage.Service.Context.new([]))
      assert {:ok, "from the row"} = Operations.download(blob)
    end

    test "an analyzer run from the row reads a mirror's copy" do
      %{blob: blob} = mirrored!("one\ntwo\nthree")
      :ok = TestService.delete(blob.key, AshStorage.Service.Context.new([]))

      blob =
        AshStorage.Test.Helpers.put_analyzers!(blob, %{
          "test_analyzer" => %{"status" => "pending"}
        })

      assert {:ok, blob} = Operations.run_analyzer(blob, :test_analyzer)
      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "complete"}
      assert blob.analysis["test_analyzer"]["line_count"] == 3
    end

    test "a variant of a mirrored blob is stored in every child and names the Mirror" do
      %{post: post, blob: blob} = mirrored!("variant")
      :ok = TestService.delete(blob.key, AshStorage.Service.Context.new([]))

      assert {:ok, %{}} = Operations.ensure_variant(post, :doc, :upper)

      variants = Ash.load!(blob, :variants).variants
      assert Enum.map(variants, & &1.variant_name) |> Enum.sort() == ["eager_upper", "upper"]

      for variant <- variants do
        assert variant.service_name == "mirrored"
        assert copies(variant.key) == [nil, @mirrored_a, @mirrored_b]
        assert {:ok, "VARIANT"} = Operations.download(variant)
      end
    end

    test ":purge_blob deletes the blob and its variants from every child" do
      %{post: post, blob: blob} = mirrored!("purge blob")
      [variant] = Ash.load!(blob, :variants).variants
      {:ok, _} = Operations.detach(post, :doc)
      blob = Ash.Seed.update!(blob, %{state: :purging})

      assert :ok = Ash.destroy(blob, action: :purge_blob)

      for key <- [blob.key, variant.key], do: assert(copies(key) == [])
    end

    # Without the `:purge_blob` trigger the destroy runs the purge itself
    test "destroying the host purges the blob from every child" do
      %{post: post, blob: blob} = mirrored!("destroy host")
      [variant] = Ash.load!(blob, :variants).variants

      Ash.destroy!(post)

      assert {:error, _} = Ash.get(AshStorage.Test.Blob, blob.id)
      for key <- [blob.key, variant.key], do: assert(copies(key) == [])
    end
  end

  defp create_post(title) do
    ConfigurablePost
    |> Ash.Changeset.for_create(:create, %{title: title})
    |> Ash.create!()
  end
end
