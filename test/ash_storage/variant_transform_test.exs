defmodule AshStorage.VariantTransformTest do
  # What a variant's transform is given, and the check of what it returns
  use AshStorage.StorageCase, async: false

  require Ash.Query

  alias AshStorage.Pipeline.Scope
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.VariantPost

  # Sends what `transform/4` was given to the process named by `:test`
  defmodule Informed do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_), do: true

    @impl true
    def transform(source_path, dest_path, _opts, source) do
      send(Process.get(:test), {:transform, source})
      File.cp!(source_path, dest_path)
      {:ok, %{}}
    end
  end

  # Sends its two paths, and the mode of each one's directory, to the
  # process that runs it, and leaves a third file beside them
  defmodule Placed do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_), do: true

    @impl true
    def transform(source_path, dest_path, _opts, _source) do
      for path <- [source_path, dest_path],
          do: send(self(), {:placed, path, File.stat!(Path.dirname(path)).mode})

      File.write!(dest_path <> ".log", "left behind")
      File.cp!(source_path, dest_path)
      {:ok, %{}}
    end
  end

  # Returns what the calling process's `:returns` holds
  defmodule Returning do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_), do: true

    @impl true
    def transform(source_path, dest_path, _opts, _source) do
      File.cp!(source_path, dest_path)
      {:ok, Process.get(:returns)}
    end
  end

  # Sends the key of the variant's row to the test, writes what the calling
  # process's `:output` holds and returns its `:returns`; `:meanwhile` is
  # called with the row first
  defmodule Converting do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_), do: true

    @impl true
    def transform(_source_path, dest_path, _opts, _source) do
      row = Process.get(:row).()
      send(self(), {:claimed_key, row.key})
      if fun = Process.get(:meanwhile), do: fun.(row)
      File.write!(dest_path, Process.get(:output, "converted"))
      {:ok, Process.get(:returns, %{})}
    end
  end

  # Has the three-argument callback of 0.x only, and does not declare the
  # behaviour, whose missing callback would be a compile warning
  defmodule ThreeArguments do
    @moduledoc false
    def accept?(_), do: true

    def transform(source_path, dest_path, _opts) do
      File.cp!(source_path, dest_path)
      {:ok, %{}}
    end
  end

  setup do
    Process.put(:test, self())
    :ok
  end

  defp source! do
    post = Ash.create!(VariantPost, %{title: "t"})

    {:ok, %{blob: blob}} =
      AshStorage.Operations.attach(post, :document, "hello",
        filename: "doc.txt",
        content_type: "text/plain",
        metadata: %{"by" => "me"}
      )

    blob
  end

  defp generate(source, module) do
    {:ok, target} = AshStorage.Pipeline.resolve(VariantPost, :document)
    variant_def = %AshStorage.VariantDefinition{name: :checked, module: module}
    AshStorage.VariantGenerator.generate(source, variant_def, target, %Scope{}, :attach)
  end

  defp row(source) do
    source.__struct__
    |> Ash.Query.filter(variant_of_blob_id == ^source.id and variant_name == "checked")
    |> Ash.read_one!(action: :read_blobs, authorize?: false)
  end

  test "transform/4 is given the source's filename, content type, size, metadata and analysis" do
    source = source!()

    assert {:ok, %{variant_status: :ready}} = generate(source, Informed)

    assert_received {:transform, given}

    assert given == %{
             filename: "doc.txt",
             content_type: "text/plain",
             byte_size: 5,
             metadata: %{"by" => "me"},
             analysis: source.analysis
           }
  end

  # POSIX modes; Windows has none
  if match?({:unix, _}, :os.type()) do
    test "a transform gets paths that only the application's user can reach, removed afterwards" do
      assert {:ok, _} = generate(source!(), Placed)

      assert_received {:placed, source_path, source_mode}
      assert_received {:placed, dest_path, dest_mode}

      for {path, mode} <- [{source_path, source_mode}, {dest_path, dest_mode}] do
        assert Bitwise.band(mode, 0o777) == 0o700
        refute File.exists?(Path.dirname(path))
      end
    end
  end

  describe "what a transform returns" do
    test "a content type with parameters is stored as it is compared" do
      Process.put(:returns, %{content_type: " Text/HTML; charset=utf-8"})

      assert {:ok, %{content_type: "text/html"}} = generate(source!(), Returning)
    end

    test "nil is not returned: the defaults apply" do
      Process.put(:returns, %{content_type: nil, filename: nil})

      assert {:ok, variant} = generate(source!(), Returning)
      assert variant.content_type == "text/plain"
      assert variant.filename == "checked_doc.txt"
    end

    for content_type <- ["text", "image/*", "text/ plain", ""] do
      test "a content type that is not a media type, #{inspect(content_type)}, fails the generation" do
        source = source!()
        Process.put(:returns, %{content_type: unquote(content_type)})

        assert {:error, {:transform_failed, message}} = generate(source, Returning)
        assert message =~ "returned the content type #{inspect(unquote(content_type))}"
        assert %{variant_status: :failed, ash_storage: state} = row(source)
        assert state["variant"]["error"] == message
      end
    end

    for filename <- ["", "a/b.txt", "a\\b.txt", "a\nb.txt", "a\0b.txt"] do
      test "the filename #{inspect(filename)} fails the generation" do
        source = source!()
        Process.put(:returns, %{filename: unquote(filename)})

        assert {:error, {:transform_failed, message}} = generate(source, Returning)
        assert message =~ "returned the filename"
        assert %{variant_status: :failed} = row(source)
      end
    end

    test "a filename that is not a string fails the generation" do
      source = source!()
      Process.put(:returns, %{filename: :thumb})

      assert {:error, _} = generate(source, Returning)
      assert %{variant_status: :failed} = row(source)
    end
  end

  describe "the variant's key" do
    setup do
      # stores or refuses by the content, and stores some before it raises
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [variant: {AshStorage.Test.RefusingUploadService, []}]
      )

      on_exit(fn -> Application.delete_env(:ash_storage, AshStorage.Test.Blob) end)

      source = source!()
      Process.put(:row, fn -> row(source) end)
      {:ok, source: source, keys: Store.list_keys()}
    end

    # What `fun` returns, and how often it updated a blob's row
    defp row_updates(fun) do
      handler = "variant-transform-test-#{System.unique_integer()}"
      test = self()
      domain = Ash.Domain.Info.short_name(AshStorage.Test.Domain)

      :telemetry.attach(
        handler,
        [:ash, domain, :update, :start],
        fn _event, _measurements, metadata, _ ->
          if self() == test and metadata.resource == AshStorage.Test.Blob,
            do: send(test, {handler, :update})
        end,
        nil
      )

      try do
        result = fun.()
        {result, count(handler, 0)}
      after
        :telemetry.detach(handler)
      end
    end

    defp count(handler, n) do
      receive do
        {^handler, :update} -> count(handler, n + 1)
      after
        0 -> n
      end
    end

    test "ends in the source's extension, and is written once, for a transform that keeps the type" do
      for returns <- [%{}, %{content_type: "text/plain"}] do
        source = source!()
        Process.put(:row, fn -> row(source) end)
        Process.put(:returns, returns)
        assert {{:ok, variant}, 1} = row_updates(fn -> generate(source, Converting) end)

        assert_received {:claimed_key, key}
        assert variant.key == key
        assert key =~ ~r/\A[0-9a-f]{56}\.txt\z/
        assert Store.download(key, []) == {:ok, "converted"}
      end
    end

    test "is written again with the extension of the type the transform returns", %{
      source: source,
      keys: keys
    } do
      Process.put(:returns, %{content_type: "image/webp"})
      assert {{:ok, variant}, 2} = row_updates(fn -> generate(source, Converting) end)

      assert_received {:claimed_key, claimed}
      assert Path.extname(claimed) == ".txt"
      assert variant.key == Path.rootname(claimed) <> ".webp"
      assert row(source).key == variant.key
      assert Store.list_keys() -- keys == [variant.key]
      assert Store.download(variant.key, []) == {:ok, "converted"}
    end

    test "loses its extension when the returned type has none", %{source: source} do
      Process.put(:returns, %{content_type: "application/x-unknown"})
      assert {:ok, variant} = generate(source, Converting)
      assert variant.key =~ ~r/\A[0-9a-f]{56}\z/
      assert Store.exists?(variant.key)
    end

    test "a failed upload leaves no file under either key", %{source: source, keys: keys} do
      Process.put(:returns, %{content_type: "image/webp"})

      Process.put(:output, "REFUSE")
      assert {:error, %AshStorage.Error.Denied{key: key}} = generate(source, Converting)
      assert Path.extname(key) == ".webp"
      assert Enum.sort(Store.list_keys()) == Enum.sort(keys)

      # stored, then raised
      Process.put(:output, "RAISE")
      assert_raise RuntimeError, fn -> generate(source, Converting) end
      assert Enum.sort(Store.list_keys()) == Enum.sort(keys)
      assert %{variant_status: :failed} = row(source)
    end

    test "is left alone, and nothing is uploaded, when another call took the claim over", %{
      source: source,
      keys: keys
    } do
      Process.put(:returns, %{content_type: "image/webp"})

      Process.put(:meanwhile, fn row ->
        Ash.Seed.update!(row, %{
          key: "another.txt",
          ash_storage: %{"v" => 1, "variant" => %{"claim" => "another"}}
        })
      end)

      assert {:error, :claim_lost} = generate(source, Converting)
      assert Enum.sort(Store.list_keys()) == Enum.sort(keys)
      assert %{variant_status: :processing, key: "another.txt"} = row(source)
    end
  end

  test "a variant module without transform/4 fails its variant, and the reason names the function" do
    source = source!()

    assert_raise UndefinedFunctionError, fn -> generate(source, ThreeArguments) end

    assert %{variant_status: :failed, ash_storage: state} = row(source)
    assert state["variant"]["error"] =~ "#{inspect(ThreeArguments)}.transform/4 is undefined"
  end
end
