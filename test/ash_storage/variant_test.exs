defmodule AshStorage.VariantTest do
  use AshStorage.StorageCase, async: false

  require Ash.Query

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

  # Tells the process in `:hold_for` that it runs, and waits for `:go`
  defmodule HeldVariant do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_), do: true

    @impl true
    def transform(source_path, dest_path, _opts) do
      send(Process.get(:hold_for), {:transforming, self()})

      receive do
        :go -> :ok
      end

      File.cp!(source_path, dest_path)
      {:ok, %{}}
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
               %AshStorage.Pipeline.Scope{},
               :request
             )

    assert variant.analysis == %{"transform" => %{"pages" => 3, "info" => %{"dpi" => 72}}}
    assert variant.metadata == %{}
    assert variant.content_type == "text/plain"

    # a transform that returns nothing else leaves analysis empty
    [eager] = Enum.filter(post.document.blob.variants, &(&1.variant_name == "eager_uppercase"))
    assert eager.analysis == %{}
  end

  describe "eager variant generation" do
    defmodule DefaultStorage do
      @moduledoc false
      use AshStorage.Test.StorageResources, host: AshStorage.VariantTest.DefaultPost
    end

    defmodule DefaultPost do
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
        blob_resource(AshStorage.VariantTest.DefaultStorage.Blob)
        attachment_resource(AshStorage.VariantTest.DefaultStorage.Attachment)

        # no `serve_through :app`: nothing would answer a first request
        has_one_attached :document do
          variant(:upper, AshStorage.Test.UppercaseVariant)
        end
      end

      attributes do
        uuid_primary_key :id
      end

      actions do
        defaults [:read, :destroy, create: []]
      end
    end

    test "a variant declared without `generate` is generated during attach" do
      post = Ash.create!(DefaultPost, %{})

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :document, "hello",
          filename: "h.txt",
          content_type: "text/plain"
        )

      assert [%{variant_name: "upper", variant_status: :ready} = variant] =
               Ash.load!(blob, :variants).variants

      assert AshStorage.Service.Test.download(variant.key, []) == {:ok, "HELLO"}
    end

    test "generates eager variants during attach" do
      post = create_post_with_document()
      blob = post.document.blob
      variants = blob.variants

      # uppercase, eager_uppercase and custom
      assert length(variants) == 3

      eager = Enum.find(variants, &(&1.variant_name == "eager_uppercase"))
      assert eager != nil
      assert eager.variant_of_blob_id == blob.id
      assert eager.content_type == "text/plain"

      {:ok, data} = AshStorage.Service.Test.download(eager.key, [])
      assert data == "HELLO WORLD"
    end

    test "the service's upload/3 receives the variant's content_type and filename in the source" do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [variant: {AshStorage.Test.ContextCapturingService, []}]
      )

      on_exit(fn -> Application.delete_env(:ash_storage, AshStorage.Test.Blob) end)

      post = create_post_with_document()
      blob = post.document.blob
      eager = Enum.find(blob.variants, &(&1.variant_name == "eager_uppercase"))

      ctx = AshStorage.Test.ContextCapturingService.captured_context(eager.key)
      source = AshStorage.Test.ContextCapturingService.captured_source(eager.key)
      assert source.content_type == "text/plain"
      assert source.filename == "eager_uppercase_test.txt"
      # the call is for the variant's row, not the source's
      assert ctx.blob.id == eager.id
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
      assert "v1:" <> hex = eager.variant_digest
      assert String.length(hex) == 16
    end
  end

  describe "variant URLs" do
    test "returns nil when attachment is nil" do
      post =
        AshStorage.Test.VariantPost
        |> Ash.Changeset.for_create(:create, %{title: "no doc"})
        |> Ash.create!()

      post = Ash.load!(post, :document_uppercase_url)
      assert post.document_uppercase_url == nil
    end

    test "give the same URL on each load" do
      post = create_post_with_document()

      post = Ash.load!(post, :document_uppercase_url)
      url1 = post.document_uppercase_url
      assert url1 =~ "http://test.local/storage/"

      post = Ash.load!(post, :document_uppercase_url)
      assert post.document_uppercase_url == url1
    end
  end

  describe "failing variants" do
    test "a failing transform stores no file and lists no variant; its row is :failed" do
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

      assert {:error, {:transform_failed, ":transform_failed"}} =
               AshStorage.VariantGenerator.generate(
                 blob,
                 variant_def,
                 target,
                 %AshStorage.Pipeline.Scope{},
                 :request
               )

      assert Enum.sort(AshStorage.Service.Test.list_keys()) == keys
      assert Enum.map(Ash.load!(blob, :variants).variants, & &1.id) == variants

      assert %{variant_status: :failed} =
               blob.__struct__
               |> Ash.Query.filter(variant_of_blob_id == ^blob.id and variant_name == "fail")
               |> Ash.read_one!(action: :read_blobs, authorize?: false)
    end
  end

  describe "variant status" do
    # A variant row that is not ready, as a claim or a failure leaves it
    defp unready!(variant, status) do
      {:ok, variant} =
        AshStorage.Pipeline.Rows.update_blob(
          variant,
          :update_blob,
          %{variant_status: status, state: :pending},
          []
        )

      variant
    end

    test "a generated variant is ready and stored" do
      post = create_post_with_document()

      for variant <- post.document.blob.variants do
        assert {variant.variant_status, variant.state} == {:ready, :stored}
      end
    end

    test "variants holds the ready rows only; all_variants holds every row" do
      post = create_post_with_document()
      [custom] = Enum.filter(post.document.blob.variants, &(&1.variant_name == "custom"))

      for status <- [:pending, :processing, :failed, :not_applicable] do
        unready!(custom, status)
        blob = Ash.load!(post.document.blob, [:variants, :all_variants])

        refute custom.id in Enum.map(blob.variants, & &1.id)
        assert custom.id in Enum.map(blob.all_variants, & &1.id)
        assert length(blob.all_variants) == length(blob.variants) + 1
      end
    end

    test "a purge removes the variant rows that are not ready, with their files" do
      post = create_post_with_document()
      [custom] = Enum.filter(post.document.blob.variants, &(&1.variant_name == "custom"))
      unready!(custom, :failed)
      assert AshStorage.Service.Test.exists?(custom.key)

      {:ok, _} = AshStorage.Operations.purge(post, :document)

      assert AshStorage.Test.Blob
             |> Ash.Query.filter(id == ^custom.id)
             |> Ash.read!(action: :read_blobs) == []

      refute AshStorage.Service.Test.exists?(custom.key)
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

    defp digest(name, module, version \\ nil),
      do:
        AshStorage.VariantDefinition.digest(%AshStorage.VariantDefinition{
          name: name,
          module: module,
          version: version
        })

    test "is a fixed encoding of the name, the options and the version" do
      opts = [
        width: 200,
        height: 100,
        ops: [resize: 1, crop: {1, 2}],
        meta: %{"b" => 1.5, a: "x"}
      ]

      # the same on every OTP release and machine
      assert digest(:thumb, {Foo, opts}) == "v1:4e16eaf7e967d305"
      assert digest(:thumb, Foo) == "v1:03e05266343d99ee"
      assert digest("thumb", Bar, 2) == "v1:188e7a3e4d37fd35"
    end

    test "sorts a map's entries by key, also past 32 keys" do
      # a map of more than 32 keys is not iterated in key order
      large = Map.new(1..40, fn i -> {"k#{i}", i} end)
      refute Map.keys(large) == Enum.sort(Map.keys(large))

      assert digest(:thumb, {Foo, meta: large}) == "v1:29ab61b82dc781f5"
    end

    test "does not depend on the module, the order of the top-level options or the name's type" do
      assert digest(:thumb, {Foo, width: 1, height: 2}) ==
               digest("thumb", {Bar, height: 2, width: 1})

      assert digest(:thumb, {Foo, meta: %{a: 1, b: 2}}) ==
               digest(:thumb, {Foo, meta: %{b: 2, a: 1}})
    end

    test "tells apart what the options say" do
      # nested lists keep their order
      refute digest(:thumb, {Foo, ops: [resize: 1, crop: 2]}) ==
               digest(:thumb, {Foo, ops: [crop: 2, resize: 1]})

      refute digest(:thumb, {Foo, format: :png}) == digest(:thumb, {Foo, format: "png"})
      refute digest(:thumb, {Foo, width: 1}) == digest(:thumb, {Foo, width: 1.0})
      refute digest(:thumb, Foo) == digest(:hero, Foo)
      refute digest(:thumb, Foo) == digest(:thumb, Foo, 2)
      refute digest(:thumb, Foo, 2) == digest(:thumb, Foo, "2")
    end

    test "a variant whose options are not data does not compile" do
      for {value, shown} <- [
            {"fn -> 1 end", "&AshStorage.VariantTest.NotData"},
            {"%URI{host: \"x\"}", "%URI{"},
            {"[make_ref()]", "#Reference"}
          ] do
        error =
          assert_raise Spark.Error.DslError, fn ->
            Code.compile_string("""
            defmodule AshStorage.VariantTest.NotData#{System.unique_integer([:positive])} do
              use Ash.Resource,
                domain: AshStorage.Test.OpenDomain,
                data_layer: Ash.DataLayer.Ets,
                extensions: [AshStorage]

              storage do
                service(:test)
                blob_resource(AshStorage.Test.Blob)
                attachment_resource(AshStorage.Test.Attachment)

                has_one_attached :document do
                  variant(:thumb, {AshStorage.Test.UppercaseVariant, opt: #{value}})
                end
              end

              attributes do
                uuid_primary_key :id
              end
            end
            """)
          end

        assert error.message =~ "The variant :thumb"
        assert error.message =~ shown
      end
    end
  end

  # The rows of a private ETS table are the process's, and the watcher's
  # process sees none of them
  test "a claimant that dies on a private ETS table leaves its watcher nothing to do, and nothing is logged" do
    test = self()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        pid =
          spawn(fn ->
            Process.put(:hold_for, test)
            post = create_post_with_document()
            {:ok, target} = AshStorage.Pipeline.resolve(AshStorage.Test.VariantPost, :document)
            variant_def = %AshStorage.VariantDefinition{name: :held, module: HeldVariant}
            send(test, {:ready, self()})
            receive do: (:start -> :ok)

            AshStorage.VariantGenerator.generate(
              post.document.blob,
              variant_def,
              target,
              %AshStorage.Pipeline.Scope{},
              :attach
            )
          end)

        # the spawns of the generation, from its start
        assert_receive {:ready, ^pid}, 5_000
        :erlang.trace(pid, true, [:procs])
        send(pid, :start)

        assert_receive {:trace, ^pid, :spawn, watcher, {:erlang, :apply, [fun, []]}}, 5_000
        assert Function.info(fun, :module) == {:module, AshStorage.VariantGenerator}
        assert_receive {:transforming, ^pid}, 5_000
        ref = Process.monitor(watcher)

        Process.exit(pid, :kill)

        assert_receive {:DOWN, ^ref, :process, ^watcher, :normal}, 5_000
      end)

    assert log == ""
  end
end
