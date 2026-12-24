defmodule AshStorage.AnalyzerTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [pending_analyzers: 1, tmp_path: 1]

  import ExUnit.CaptureLog

  alias AshStorage.Operations

  defmodule TooLargeAnalyzer do
    @moduledoc false
    @behaviour AshStorage.Analyzer

    @impl true
    def accept?(_), do: true

    @impl true
    def analyze(_path, _opts), do: {:error, "too large"}
  end

  defmodule LongReasonAnalyzer do
    @moduledoc false
    @behaviour AshStorage.Analyzer

    @impl true
    def accept?(_), do: true

    @impl true
    def analyze(_path, _opts), do: {:error, {:unreadable, String.duplicate("x", 600)}}
  end

  defmodule RaisingAnalyzer do
    @moduledoc false
    @behaviour AshStorage.Analyzer

    @impl true
    def accept?(_), do: true

    @impl true
    def analyze(_path, _opts), do: raise(ArgumentError, "not a PDF")
  end

  # Returns what the calling process's `:returns` holds
  defmodule ReturningAnalyzer do
    @moduledoc false
    @behaviour AshStorage.Analyzer

    @impl true
    def accept?(_), do: true

    @impl true
    def analyze(_path, _opts), do: Process.get(:returns)
  end

  defmodule AtomKeysAnalyzer do
    @moduledoc false
    @behaviour AshStorage.Analyzer

    @impl true
    def accept?(_), do: true

    @impl true
    def analyze(_path, _opts), do: {:ok, %{width: 1, nested: %{depth: [%{at: 2}]}}}
  end

  # Sends the path it is given, and the mode of the path's directory, to the
  # process that runs it
  defmodule PlaceAnalyzer do
    @moduledoc false
    @behaviour AshStorage.Analyzer

    @impl true
    def accept?(_), do: true

    @impl true
    def analyze(path, _opts) do
      send(self(), {:analyzed, path, File.stat!(Path.dirname(path)).mode})
      {:ok, %{}}
    end
  end

  # A polymorphic attachment resource for the hosts of this file
  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [
        {"failure_post", AshStorage.AnalyzerTest.FailurePost}
      ]
  end

  defmodule FailurePost do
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
      attachment_resource(AshStorage.AnalyzerTest.Storage.Attachment)

      has_one_attached :too_large do
        analyzer(AshStorage.AnalyzerTest.TooLargeAnalyzer)
      end

      has_one_attached :atoms do
        analyzer(AshStorage.AnalyzerTest.AtomKeysAnalyzer)
      end

      # one module twice, under two names: each result is kept apart
      has_one_attached :counted do
        analyzer(:lines, AshStorage.Test.TestAnalyzer)
        analyzer(:words, {AshStorage.Test.TestAnalyzer, include_word_count: true})
      end

      has_one_attached :long_reason do
        analyzer(AshStorage.AnalyzerTest.LongReasonAnalyzer)
      end

      # the second runs after the first has raised
      has_one_attached :raised do
        analyzer(:raising, AshStorage.AnalyzerTest.RaisingAnalyzer)
        analyzer(:lines, AshStorage.Test.TestAnalyzer)
      end

      has_one_attached :returned do
        analyzer(:returning, AshStorage.AnalyzerTest.ReturningAnalyzer)
      end

      has_one_attached :placed do
        analyzer(AshStorage.AnalyzerTest.PlaceAnalyzer)
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]
    end
  end

  defp create_post!(title \\ "test") do
    AshStorage.Test.AnalyzablePost
    |> Ash.Changeset.for_create(:create, %{title: title})
    |> Ash.create!()
  end

  # POSIX modes; Windows has none
  if match?({:unix, _}, :os.type()) do
    test "an analyzer gets a path that only the application's user can reach, removed afterwards" do
      {:ok, _} = Operations.attach(Ash.create!(FailurePost), :placed, "hello", filename: "a.txt")

      assert_received {:analyzed, path, mode}
      assert Bitwise.band(mode, 0o777) == 0o700
      refute File.exists?(Path.dirname(path))
    end
  end

  describe "eager analyzers" do
    test "passes opts to analyzer" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        Operations.attach(post, :photo, "hello world",
          filename: "photo.txt",
          content_type: "text/plain"
        )

      # TestAnalyzer with include_word_count: true
      assert blob.analysis["test_analyzer"]["word_count"] == 2
      assert blob.analysis["test_analyzer"]["line_count"] == 1
    end

    test "skips analyzers that don't accept the content type" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        Operations.attach(post, :photo, "hello",
          filename: "photo.txt",
          content_type: "text/plain"
        )

      # ImageAnalyzer doesn't accept text/plain
      refute Map.has_key?(blob.analysis, "image_analyzer")
      # and its entry says it was skipped
      assert blob.ash_storage["analyzers"]["image_analyzer"]["status"] == "skipped"
    end

    test "marks failed analyzers as error and continues" do
      post = create_post!()

      log =
        capture_log(fn ->
          {:ok, %{blob: blob}} =
            Operations.attach(post, :risky_file, "hello world",
              filename: "risky.txt",
              content_type: "text/plain"
            )

          send(self(), {:blob, blob})
        end)

      assert_received {:blob, blob}
      failing = blob.ash_storage["analyzers"]["failing_analyzer"]
      assert failing["status"] == "error"
      assert failing["error"] == ":analysis_failed"
      assert log =~ "failing_analyzer"
      assert log =~ blob.id
      # TestAnalyzer should still run successfully after the failure
      assert blob.ash_storage["analyzers"]["test_analyzer"]["status"] == "complete"
      refute Map.has_key?(blob.ash_storage["analyzers"]["test_analyzer"], "error")
      assert blob.analysis["test_analyzer"]["line_count"] == 1
    end

    test "a later success clears the reason of an earlier failure" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        Operations.attach(post, :document, "one\ntwo",
          filename: "a.txt",
          content_type: "text/plain"
        )

      key = "test_analyzer"

      blob =
        AshStorage.Test.Helpers.put_analyzers!(blob, %{
          key => %{"status" => "error", "error" => ":earlier"}
        })

      assert {:ok, blob} = Operations.run_analyzer(blob, :test_analyzer)
      assert blob.ash_storage["analyzers"][key] == %{"status" => "complete"}
    end

    test "keeps a reason given as text as it is" do
      post = Ash.create!(FailurePost, %{})

      {:ok, %{blob: blob}} =
        Operations.attach(post, :too_large, "data", filename: "big.bin")

      assert blob.ash_storage["analyzers"]["too_large_analyzer"]["error"] == "too large"
    end

    test "an analyzer that raises is recorded with the message, and the attach goes on" do
      post = Ash.create!(FailurePost)

      log =
        capture_log(fn ->
          assert {:ok, %{blob: blob}} =
                   Operations.attach(post, :raised, "one\ntwo",
                     filename: "a.txt",
                     content_type: "text/plain"
                   )

          assert blob.ash_storage["analyzers"] == %{
                   "raising" => %{"status" => "error", "error" => "not a PDF"},
                   "lines" => %{"status" => "complete"}
                 }

          assert Map.keys(blob.analysis) == ["lines"]
        end)

      assert log =~ "AshStorage analyzer raising failed"
      assert %{blob: %{}} = Ash.load!(post, raised: :blob).raised
    end

    for returned <- [:ok, {:ok, "text"}, nil] do
      test "an analyzer that returns #{inspect(returned)} is recorded as failed" do
        Process.put(:returns, unquote(returned))

        capture_log(fn ->
          assert {:ok, %{blob: blob}} =
                   Operations.attach(Ash.create!(FailurePost), :returned, "x", filename: "a.txt")

          assert blob.ash_storage["analyzers"]["returning"] == %{
                   "status" => "error",
                   "error" =>
                     "AshStorage.AnalyzerTest.ReturningAnalyzer.analyze/2 returned " <>
                       "#{inspect(unquote(returned))}, which is neither {:ok, map} nor " <>
                       "{:error, reason}"
                 }

          assert blob.analysis == %{}
        end)
      end
    end

    test "cuts a long reason to 500 characters" do
      post = Ash.create!(FailurePost, %{})

      {:ok, %{blob: blob}} =
        Operations.attach(post, :long_reason, "data", filename: "odd.bin")

      error = blob.ash_storage["analyzers"]["long_reason_analyzer"]["error"]
      assert String.length(error) == 500
      assert String.starts_with?(error, "{:unreadable, ")
    end

    test "no analyzers configured means no analysis" do
      regular_post =
        AshStorage.Test.Post
        |> Ash.Changeset.for_create(:create, %{title: "regular"})
        |> Ash.create!()

      {:ok, %{blob: blob}} =
        Operations.attach(regular_post, :cover_image, "data",
          filename: "f.txt",
          content_type: "text/plain"
        )

      assert blob.ash_storage == %{}
      assert blob.analysis == %{}
      assert blob.metadata == %{}
    end

    test "works with Ash.Type.File input" do
      post = create_post!()
      path = tmp_path("ash_storage_analyzer_test.txt")
      File.write!(path, "line one\nline two\n")

      file = Ash.Type.File.from_path(path)

      {:ok, %{blob: blob}} =
        Operations.attach(post, :document, file,
          filename: "test.txt",
          content_type: "text/plain"
        )

      assert blob.analysis["test_analyzer"]["line_count"] == 3
    end

    test "leaves the caller's metadata as it is" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        Operations.attach(post, :document, "hello",
          filename: "hello.txt",
          content_type: "text/plain",
          metadata: %{"custom" => "value"}
        )

      assert blob.metadata == %{"custom" => "value"}
      assert blob.analysis["test_analyzer"]["line_count"] == 1
    end

    test "keeps each analyzer's result under its name, so equal keys do not collide" do
      post = Ash.create!(FailurePost, %{})

      {:ok, %{blob: blob}} =
        Operations.attach(post, :counted, "one two\nthree",
          filename: "c.txt",
          content_type: "text/plain"
        )

      assert blob.analysis == %{
               "lines" => %{"line_count" => 2},
               "words" => %{"line_count" => 2, "word_count" => 3}
             }

      assert blob.metadata == %{}
    end

    test "stores a result with string keys" do
      post = Ash.create!(FailurePost, %{})
      {:ok, %{blob: blob}} = Operations.attach(post, :atoms, "x", filename: "a.txt")

      assert blob.analysis["atom_keys_analyzer"] ==
               %{"width" => 1, "nested" => %{"depth" => [%{"at" => 2}]}}

      assert Ash.get!(AshStorage.Test.Blob, blob.id).analysis == blob.analysis
    end

    test "an entry holds the analyzer's status only, not its options" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        Operations.attach(post, :photo, "data",
          filename: "photo.txt",
          content_type: "text/plain"
        )

      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "complete"}
      assert blob.analysis["test_analyzer"]["word_count"] == 1
    end
  end

  describe ":complete_analysis" do
    setup do
      {:ok, %{blob: blob}} =
        Operations.attach(create_post!(), :photo, "data",
          filename: "photo.txt",
          content_type: "text/plain"
        )

      %{blob: AshStorage.Test.Helpers.put_analyzers!(blob, pending_analyzers([:a, :b]))}
    end

    test "refuses an analyzer the blob has no entry for, and writes nothing", %{blob: blob} do
      assert {:error, %Ash.Error.Invalid{errors: [error]}} =
               Ash.update(blob, %{analyzer: "unknown", status: "complete", result: %{"x" => 1}},
                 action: :complete_analysis
               )

      assert %Ash.Error.Changes.InvalidArgument{field: :analyzer} = error
      assert Exception.message(error) =~ ~s("unknown")

      stored = Ash.get!(AshStorage.Test.Blob, blob.id)
      assert stored.ash_storage == blob.ash_storage
      assert stored.analysis == blob.analysis
    end

    test "refuses a status no outcome has", %{blob: blob} do
      assert {:error, %Ash.Error.Invalid{errors: [error]}} =
               Ash.update(blob, %{analyzer: "a", status: "pending"}, action: :complete_analysis)

      assert %Ash.Error.Changes.InvalidArgument{field: :status} = error
    end

    test "two completions from one stale copy of the blob both land", %{blob: blob} do
      assert {:ok, _} =
               Ash.update(blob, %{analyzer: "a", status: "complete", result: %{"a" => 1}},
                 action: :complete_analysis
               )

      assert {:ok, updated} =
               Ash.update(blob, %{analyzer: "b", status: "error", error: "failed"},
                 action: :complete_analysis
               )

      assert updated.ash_storage["analyzers"]["a"] == %{"status" => "complete"}
      assert updated.ash_storage["analyzers"]["b"] == %{"status" => "error", "error" => "failed"}
      assert updated.analysis["a"] == %{"a" => 1}
      refute Map.has_key?(updated.analysis, "b")
      refute Map.has_key?(updated.metadata, "a")
    end
  end
end
