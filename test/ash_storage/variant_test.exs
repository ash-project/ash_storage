defmodule AshStorage.VariantTest do
  use AshStorage.StorageCase, async: false

  defmodule PagedVariant do
    @moduledoc false
    # Returns keys besides the content type
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_), do: true

    @impl true
    def transform(source_path, dest_path, _opts) do
      File.cp!(source_path, dest_path)
      {:ok, %{content_type: "text/plain", pages: 3, info: %{dpi: 72}}}
    end
  end

  defp create_post_with_document(content \\ "hello world") do
    post =
      AshStorage.Test.VariantPost
      |> Ash.Changeset.for_create(:create, %{title: "test"})
      |> Ash.create!()

    {:ok, %{record: post}} =
      AshStorage.Operations.attach(post, :document, content,
        filename: "test.txt",
        content_type: "text/plain"
      )

    Ash.load!(post, document: [blob: :variants])
  end

  test "a transform's other keys are in the variant row's analysis, not its metadata" do
    post = create_post_with_document()
    {:ok, target} = AshStorage.Pipeline.resolve(AshStorage.Test.VariantPost, :document)

    variant_def = %AshStorage.VariantDefinition{
      name: :paged,
      module: PagedVariant,
      generate: :eager
    }

    assert {:ok, variant} =
             AshStorage.VariantGenerator.generate(
               post.document.blob,
               variant_def,
               target,
               %AshStorage.Pipeline.Scope{}
             )

    assert variant.analysis == %{"transform" => %{"pages" => 3, "info" => %{"dpi" => 72}}}
    assert variant.metadata == %{}
    assert variant.content_type == "text/plain"

    # a transform that returns nothing else leaves analysis empty
    [eager] = Enum.filter(post.document.blob.variants, &(&1.variant_name == "eager_uppercase"))
    assert eager.analysis == %{}
  end

  describe "eager variant generation" do
    test "generates eager variants during attach" do
      post = create_post_with_document()
      blob = post.document.blob
      variants = blob.variants

      # eager_uppercase and custom should be generated, uppercase is on_demand
      assert length(variants) == 2

      eager = Enum.find(variants, &(&1.variant_name == "eager_uppercase"))
      assert eager != nil
      assert eager.variant_of_blob_id == blob.id
      assert eager.content_type == "text/plain"

      {:ok, data} = AshStorage.Service.Test.download(eager.key, [])
      assert data == "HELLO WORLD"
    end

    test "the service's upload/3 receives the variant's content_type and filename" do
      Application.put_env(:ash_storage, AshStorage.Test.VariantPost,
        storage: [service: {AshStorage.Test.ContextCapturingService, []}]
      )

      on_exit(fn -> Application.delete_env(:ash_storage, AshStorage.Test.VariantPost) end)

      post = create_post_with_document()
      blob = post.document.blob
      eager = Enum.find(blob.variants, &(&1.variant_name == "eager_uppercase"))

      ctx = AshStorage.Test.ContextCapturingService.captured_context(eager.key)
      assert ctx != nil
      assert ctx.content_type == "text/plain"
      assert ctx.filename == "eager_uppercase_test.txt"
    end

    test "passes opts to transform" do
      post = create_post_with_document()
      blob = post.document.blob

      custom = Enum.find(blob.variants, &(&1.variant_name == "custom"))
      assert custom != nil

      {:ok, data} = AshStorage.Service.Test.download(custom.key, [])
      assert data == "HELLO WORLD!!!"
    end

    test "stores variant metadata on blob" do
      post = create_post_with_document()
      blob = post.document.blob

      eager = Enum.find(blob.variants, &(&1.variant_name == "eager_uppercase"))
      assert eager.variant_digest != nil
      assert is_binary(eager.variant_digest)
      assert String.length(eager.variant_digest) == 16
    end
  end

  describe "on-demand variant generation" do
    test "generates variant via URL calculation on first load" do
      post = create_post_with_document()

      # The :uppercase variant is on_demand, so no variant blob yet
      blob = post.document.blob
      on_demand = Enum.find(blob.variants, &(&1.variant_name == "uppercase"))
      assert on_demand == nil

      # Loading the URL calculation triggers generation
      post = Ash.load!(post, :document_uppercase_url)
      assert post.document_uppercase_url =~ "http://test.local/storage/"

      # Now the variant blob should exist
      post = Ash.load!(post, document: [blob: :variants])
      on_demand = Enum.find(post.document.blob.variants, &(&1.variant_name == "uppercase"))
      assert on_demand != nil

      {:ok, data} = AshStorage.Service.Test.download(on_demand.key, [])
      assert data == "HELLO WORLD"
    end

    test "returns nil when attachment is nil" do
      post =
        AshStorage.Test.VariantPost
        |> Ash.Changeset.for_create(:create, %{title: "no doc"})
        |> Ash.create!()

      post = Ash.load!(post, :document_uppercase_url)
      assert post.document_uppercase_url == nil
    end

    test "reuses existing variant blob on subsequent loads" do
      post = create_post_with_document()

      # First load generates
      post = Ash.load!(post, :document_uppercase_url)
      url1 = post.document_uppercase_url

      # Second load should reuse (same URL)
      post = Ash.load!(post, :document_uppercase_url)
      assert post.document_uppercase_url == url1
    end
  end

  describe "failing variants" do
    test "failing transform does not create a variant blob" do
      post =
        AshStorage.Test.VariantPost
        |> Ash.Changeset.for_create(:create, %{title: "test"})
        |> Ash.create!()

      {:ok, %{record: post}} =
        AshStorage.Operations.attach(post, :document, "hello",
          filename: "test.txt",
          content_type: "text/plain"
        )

      post = Ash.load!(post, document: [blob: :variants])
      blob = post.document.blob

      # FailingVariant always returns {:error, :transform_failed}
      # Try generating manually
      variant_def = %AshStorage.VariantDefinition{
        name: :fail,
        module: AshStorage.Test.FailingVariant,
        generate: :on_demand
      }

      {:ok, target} = AshStorage.Pipeline.resolve(AshStorage.Test.VariantPost, :document)
      keys = Enum.sort(AshStorage.Service.Test.list_keys())
      variants = Enum.map(blob.variants, & &1.id)

      assert {:error, :transform_failed} =
               AshStorage.VariantGenerator.generate(
                 blob,
                 variant_def,
                 target,
                 %AshStorage.Pipeline.Scope{}
               )

      assert Enum.sort(AshStorage.Service.Test.list_keys()) == keys
      assert Enum.map(Ash.load!(blob, :variants).variants, & &1.id) == variants
    end
  end

  describe "variant digest" do
    test "different opts produce different digests" do
      d1 =
        AshStorage.VariantDefinition.digest(%AshStorage.VariantDefinition{
          name: :test,
          module: {AshStorage.Test.UppercaseVariant, width: 100}
        })

      d2 =
        AshStorage.VariantDefinition.digest(%AshStorage.VariantDefinition{
          name: :test,
          module: {AshStorage.Test.UppercaseVariant, width: 200}
        })

      assert d1 != d2
    end

    test "same opts produce same digests" do
      d1 =
        AshStorage.VariantDefinition.digest(%AshStorage.VariantDefinition{
          name: :test,
          module: AshStorage.Test.UppercaseVariant
        })

      d2 =
        AshStorage.VariantDefinition.digest(%AshStorage.VariantDefinition{
          name: :test,
          module: AshStorage.Test.UppercaseVariant
        })

      assert d1 == d2
    end
  end
end
