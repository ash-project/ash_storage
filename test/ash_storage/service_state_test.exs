defmodule AshStorage.ServiceStateTest do
  # What a service keeps per blob: written when the blob is stored and when a
  # variant's generation ends, and handed back as `ctx.state`
  use AshStorage.StorageCase, async: false

  alias AshStorage.Operations
  alias AshStorage.Pipeline.Scope
  alias AshStorage.Test.StatefulService

  # A polymorphic attachment resource for the host of this file
  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [{"state_post", AshStorage.ServiceStateTest.Post}]
  end

  defmodule Post do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:stateful)
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.ServiceStateTest.Storage.Attachment)

      has_one_attached :doc do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end

      has_one_attached(:mirrored, service: :stateful_mirror)
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]
    end
  end

  # Returns what the test put under `:upload_result`
  defmodule Returns do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def upload(_key, _source, _ctx), do: Process.get(:upload_result)
  end

  defp attach!(name \\ :doc, content, opts \\ []) do
    post = Ash.create!(Post, %{})

    {:ok, %{blob: blob}} =
      Operations.attach(
        post,
        name,
        content,
        [filename: "f.txt", content_type: "text/plain"] ++ opts
      )

    {post, blob}
  end

  test "is written when the blob is stored" do
    {_post, blob} = attach!("kept")
    assert blob.ash_storage["service"] == %{"stored_as" => blob.key}
  end

  test "is written when a variant's generation ends, for the variant's file" do
    {_post, blob} = attach!("kept")
    [variant] = Ash.load!(blob, :variants).variants

    assert variant.ash_storage["service"] == %{"stored_as" => variant.key}
    refute Map.has_key?(variant.ash_storage, "variant")
  end

  test "is handed back to every later call for the blob" do
    {post, blob} = attach!("kept")
    state = %{"stored_as" => blob.key}

    assert {:ok, "kept"} = Operations.download(blob)
    assert StatefulService.seen(:download, blob.key) == state

    assert {:ok, stream} = Operations.stream_download(blob)
    assert Enum.join(stream) == "kept"

    assert {:ok, {module, ctx}} = AshStorage.Pipeline.Service.for_blob(blob, %Scope{})
    assert ctx.state == state
    assert {:ok, _} = module.head(blob.key, ctx)
    assert StatefulService.seen(:head, blob.key) == state

    post = Ash.load!(post, :doc_url)
    assert is_binary(post.doc_url)
    assert StatefulService.seen(:url, blob.key) == state

    {:ok, _} = Operations.purge(post, :doc)
    assert StatefulService.seen(:delete, blob.key) == state
  end

  test "a variant's upload gets no state, not its source's" do
    {_post, blob} = attach!("kept")
    [variant] = Ash.load!(blob, :variants).variants

    assert StatefulService.seen(:upload, variant.key) == nil
  end

  test "is given to the delete when a variant's row cannot be written after its upload" do
    post = Ash.create!(Post, %{})

    # the source stores; its variant, "VANISH", destroys the variant's row
    Operations.attach(post, :doc, "vanish", filename: "f.txt", content_type: "text/plain")

    [key] = StatefulService.keys_for("VANISH")
    assert StatefulService.seen(:delete, key) == %{"stored_as" => key}
    refute AshStorage.Service.Test.exists?(key)
  end

  test "a variant generated again without a state drops the one its row held" do
    {_post, source} = attach!("stateless")
    [variant] = Ash.load!(source, :variants).variants
    refute Map.has_key?(variant.ash_storage, "service")

    # a row left pending with a state from an earlier file
    Ash.Seed.update!(variant, %{
      variant_status: :pending,
      ash_storage: %{"v" => 1, "service" => %{"stored_as" => "an earlier file"}}
    })

    {:ok, target} = AshStorage.Pipeline.resolve(Post, :doc)
    [variant_def] = target.attachment.variants

    assert {:ok, generated} =
             AshStorage.VariantGenerator.generate(source, variant_def, target, %Scope{}, :request)

    refute Map.has_key?(generated.ash_storage, "service")
    refute Map.has_key?(Ash.get!(AshStorage.Test.Blob, variant.id).ash_storage, "service")
  end

  test "the source the pipeline builds carries the SHA-256, content type, filename and path" do
    upload = AshStorage.Test.Helpers.plug_upload("from a file", "kept.txt", "text/plain")
    post = Ash.create!(Post, %{})

    {:ok, %{blob: blob}} =
      Operations.attach(post, :doc, upload, filename: "kept.txt", content_type: "text/plain")

    source = StatefulService.source(blob.key)

    assert source.checksum == {:sha256, Base.encode64(:crypto.hash(:sha256, "from a file"))}
    assert source.content_type == "text/plain"
    assert source.filename == "kept.txt"
    assert source.byte_size == 11
    assert source.path == upload.path
  end

  test "is not kept when the service returns none" do
    {_post, blob} = attach!("STATELESS")
    refute Map.has_key?(blob.ash_storage || %{}, "service")

    assert {:ok, "STATELESS"} = Operations.download(blob)
    assert StatefulService.seen(:download, blob.key) == nil
  end

  test "a result with another key fails the attach, names the key, and leaves no row and no file" do
    post = Ash.create!(Post, %{})

    # the service returns `:metadata` while the caller gives metadata
    assert {:error, error} =
             Operations.attach(post, :doc, "ATTRIBUTES",
               filename: "f.txt",
               metadata: %{"from" => "caller"}
             )

    assert Exception.message(error) =~
             "AshStorage.Test.StatefulService.upload/3 returned :metadata"

    assert Ash.read!(AshStorage.Test.Blob, action: :read_blobs) == []
    assert AshStorage.Service.Test.list_keys() == []
  end

  # a service's result used to overwrite the metadata the caller gave
  test "the caller's metadata survives the upload" do
    {_post, blob} = attach!(:doc, "kept", metadata: %{"from" => "caller"})

    assert blob.metadata == %{"from" => "caller"}
    assert Ash.get!(AshStorage.Test.Blob, blob.id).metadata == %{"from" => "caller"}
  end

  describe "a result upload/3 may not return" do
    for {title, result, message} <- [
          {"a bare :ok", :ok, "returned :ok; it returns {:ok, %{}}"},
          {"a struct", {:ok, %URI{}}, "returned {:ok, a struct URI}"},
          {"a struct as the state", {:ok, %{state: %URI{}}},
           "returned a :state that is not a map"},
          {"a state that is not a map", {:ok, %{state: [1]}},
           "returned a :state that is not a map: a list"}
        ] do
      test "is an ArgumentError naming the module: #{title}" do
        Process.put(:upload_result, unquote(Macro.escape(result)))

        assert {:error, %ArgumentError{message: message}} =
                 AshStorage.Pipeline.Service.upload(
                   Returns,
                   "k",
                   AshStorage.Service.Source.new("x"),
                   AshStorage.Service.Context.new([])
                 )

        assert message =~ inspect(Returns)
        assert message =~ unquote(message)
      end
    end

    test "is refused without any part of what it holds" do
      for result <- [
            {:ok, %{state: [file_key: "TOPSECRET"]}},
            {:ok, [state: %{"file_key" => "TOPSECRET"}]},
            {:ok, {"TOPSECRET"}},
            {:stored, "TOPSECRET"},
            {:ok, %{state: %{"file_key" => "TOPSECRET"}}, :extra}
          ] do
        Process.put(:upload_result, result)

        assert {:error, %ArgumentError{message: message}} =
                 AshStorage.Pipeline.Service.upload(
                   Returns,
                   "k",
                   AshStorage.Service.Source.new("x"),
                   AshStorage.Service.Context.new([])
                 )

        refute message =~ "TOPSECRET"
      end
    end

    test "is not refused when it is a map with a :state that is a map, or none" do
      for result <- [{:ok, %{}}, {:ok, %{state: %{"a" => 1}}}, {:ok, %{state: nil}}] do
        Process.put(:upload_result, result)

        assert {:ok, _} =
                 AshStorage.Pipeline.Service.upload(
                   Returns,
                   "k",
                   AshStorage.Service.Source.new("x"),
                   AshStorage.Service.Context.new([])
                 )
      end
    end
  end

  describe "through a Mirror" do
    test "is kept under the child's name and handed back to it" do
      {post, blob} = attach!(:mirrored, "mirrored")
      child_state = %{"stored_as" => blob.key}

      assert blob.ash_storage["service"] == %{"stateful" => child_state}

      {:ok, _} = Operations.purge(post, :mirrored)
      assert StatefulService.seen(:delete, blob.key) == child_state
    end
  end
end
