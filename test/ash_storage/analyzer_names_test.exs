defmodule AshStorage.AnalyzerNamesTest do
  # The names of analyzers in the DSL: the forms of `analyzer`, the default
  # name, and the names that do not compile.
  use ExUnit.Case, async: true

  alias AshStorage.Test.{ImageAnalyzer, TestAnalyzer}

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [{"named_post", AshStorage.AnalyzerNamesTest.Post}]
  end

  defmodule Post do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    storage do
      service({AshStorage.Service.Test, []})
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.AnalyzerNamesTest.Storage.Attachment)

      has_one_attached :file do
        analyzer(AshStorage.Test.TestAnalyzer)
        analyzer(:words, {AshStorage.Test.TestAnalyzer, include_word_count: true})
        analyzer({AshStorage.Test.ImageAnalyzer, []}, analyze: :eager)

        analyzer :failing do
          module(AshStorage.Test.FailingAnalyzer)
        end
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  test "an analyzer is named by its first argument, or after its module" do
    {:ok, attachment} = AshStorage.Info.attachment(Post, :file)

    assert [
             %{name: :test_analyzer, module: TestAnalyzer},
             %{name: :words, module: {TestAnalyzer, [include_word_count: true]}},
             %{name: :image_analyzer, module: {ImageAnalyzer, []}, analyze: :eager},
             %{name: :failing, module: AshStorage.Test.FailingAnalyzer}
           ] = attachment.analyzers
  end

  test "two analyzers with one name in an attachment do not compile" do
    error =
      compile_host(:duplicate, """
      analyzer(AshStorage.Test.TestAnalyzer)
      analyzer(:test_analyzer, AshStorage.Test.ImageAnalyzer)
      """)

    assert error.message =~ "more than one analyzer named :test_analyzer"
    assert error.message =~ "analyzer :test_analyzer, AshStorage.Test.TestAnalyzer"
    assert error.message =~ "analyzer :test_analyzer, AshStorage.Test.ImageAnalyzer"
  end

  test "one module twice without names does not compile" do
    error =
      compile_host(:same_module, """
      analyzer(AshStorage.Test.TestAnalyzer)
      analyzer({AshStorage.Test.TestAnalyzer, include_word_count: true})
      """)

    assert error.message =~ "more than one analyzer named :test_analyzer"
  end

  test "a name that is not a lowercase atom does not compile" do
    error = compile_host(:bad_name, "analyzer(:Dimensions, AshStorage.Test.ImageAnalyzer)")
    assert Exception.message(error) =~ "lowercase atom"
  end

  test "a name that ends in a newline does not compile" do
    error =
      compile_host(:newline_name, ~S|analyzer(:"dimensions\n", AshStorage.Test.ImageAnalyzer)|)

    assert Exception.message(error) =~ "lowercase atom"
  end

  test "a module in the place of the name does not compile" do
    error =
      compile_host(
        :module_name,
        "analyzer(AshStorage.Test.ImageAnalyzer, AshStorage.Test.ImageAnalyzer)"
      )

    assert Exception.message(error) =~ "lowercase atom"
  end

  test "a name without a module does not compile" do
    error = compile_host(:no_module, "analyzer(:dimensions)")
    assert Exception.message(error) =~ "needs a module"
  end

  defp compile_host(name, analyzers) do
    assert_raise Spark.Error.DslError, fn ->
      Code.compile_string("""
      defmodule #{inspect(Module.concat(__MODULE__, Macro.camelize("#{name}")))} do
        use Ash.Resource,
          domain: AshStorage.Test.OpenDomain,
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshStorage]

        storage do
          service({AshStorage.Service.Test, []})
          blob_resource(AshStorage.Test.Blob)
          attachment_resource(AshStorage.AnalyzerNamesTest.Storage.Attachment)

          has_one_attached :file do
            #{analyzers}
          end
        end

        attributes do
          uuid_primary_key :id
        end
      end
      """)
    end
  end
end
