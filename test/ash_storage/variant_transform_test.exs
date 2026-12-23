defmodule AshStorage.VariantTransformTest do
  # What a variant's transform is given, and the check of what it returns
  use AshStorage.StorageCase, async: false

  import ExUnit.CaptureIO

  require Ash.Query

  alias AshStorage.Pipeline.Scope
  alias AshStorage.Test.VariantPost

  # Sends what `transform/4` was given to the process named by `:test`
  defmodule Informed do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_), do: true

    @impl true
    def transform(source_path, dest_path, _opts, source) do
      send(Process.get(:test), {:transform, 4, source})
      File.cp!(source_path, dest_path)
      {:ok, %{}}
    end
  end

  # Defines both; the generator calls `transform/4`
  defmodule Both do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_), do: true

    @impl true
    def transform(source_path, dest_path, _opts) do
      send(Process.get(:test), {:transform, 3})
      File.cp!(source_path, dest_path)
      {:ok, %{}}
    end

    @impl true
    def transform(source_path, dest_path, _opts, _source) do
      send(Process.get(:test), {:transform, 4})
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
    def transform(source_path, dest_path, _opts) do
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
    def transform(source_path, dest_path, _opts) do
      File.cp!(source_path, dest_path)
      {:ok, Process.get(:returns)}
    end
  end

  defmodule Neither do
    @moduledoc false
    def accept?(_), do: true
  end

  # The storage of the host compiled below
  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources, host: AshStorage.VariantTransformTest.NeitherHost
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

    assert_received {:transform, 4, given}

    assert given == %{
             filename: "doc.txt",
             content_type: "text/plain",
             byte_size: 5,
             metadata: %{"by" => "me"},
             analysis: source.analysis
           }
  end

  test "a module with both callbacks is called with four arguments" do
    assert {:ok, _} = generate(source!(), Both)
    assert_received {:transform, 4}
    refute_received {:transform, 3}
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

  describe "a variant module with neither transform/3 nor transform/4" do
    test "fails its generation with an error that names it" do
      source = source!()

      assert {:error, {:transform_failed, message}} = generate(source, Neither)
      assert message =~ "#{inspect(Neither)} defines neither transform/3 nor transform/4"
      assert %{variant_status: :failed} = row(source)
    end

    test "warns when its host compiles" do
      module = Module.concat(__MODULE__, NeitherHost)

      output =
        capture_io(:stderr, fn ->
          Code.compile_string("""
          defmodule #{inspect(module)} do
            use Ash.Resource,
              domain: AshStorage.Test.OpenDomain,
              data_layer: Ash.DataLayer.Ets,
              extensions: [AshStorage]

            ets do
              private? true
            end

            storage do
              service :test
              blob_resource #{inspect(Storage.Blob)}
              attachment_resource #{inspect(Storage.Attachment)}

              has_one_attached :document do
                variant :broken, #{inspect(Neither)}, generate: :eager
              end
            end

            attributes do
              uuid_primary_key :id
            end
          end
          """)
        end)

      assert {:error, %Spark.Error.DslError{message: message}} =
               AshStorage.Verifiers.ValidateVariantModules.verify(module.spark_dsl_config())

      assert message =~ "The variant :broken of :document"
      assert message =~ "#{inspect(Neither)}, which defines neither transform/3 nor transform/4"
      assert output =~ "defines neither transform/3 nor transform/4"
    end
  end
end
