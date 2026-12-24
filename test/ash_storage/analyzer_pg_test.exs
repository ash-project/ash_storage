defmodule AshStorage.AnalyzerPgTest do
  # Background analyzers on Postgres. A job runs each pending analyzer with
  # the module and options its declaration has when the job runs, found
  # through the attachment rows that hold the blob: rows of a
  # `belongs_to_resource` attachment resource and of a polymorphic one.
  use AshStorage.RepoCase, async: false

  import ExUnit.CaptureLog

  import AshStorage.Test.Helpers,
    only: [
      drain: 2,
      link!: 3,
      pending_analyzers: 1,
      plug_upload: 2,
      put_analyzers!: 2,
      signed_id: 3
    ]

  alias AshStorage.Operations

  # Jobs run without an actor: the triggers have no actor persister
  use AshStorage.Test.StorageResources,
    data_layer: :postgres,
    attachment: false,
    oban: [triggers: [:run_pending_analyzers], max_attempts: 1]

  alias __MODULE__.Blob

  defmodule OptsAnalyzer do
    @moduledoc false
    # Returns the options it was called with, as Elixir terms
    @behaviour AshStorage.Analyzer

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def analyze(_path, opts), do: {:ok, %{"opts" => inspect(opts)}}
  end

  defmodule ProbeAnalyzer do
    @moduledoc false
    # Says whether it runs inside a transaction
    @behaviour AshStorage.Analyzer

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def analyze(_path, _opts),
      do: {:ok, %{"in_transaction" => AshStorage.TestRepo.in_transaction?()}}
  end

  defmodule MarkProbeAnalyzer do
    @moduledoc false
    # Counts, while it runs, the blobs marked for the analyzer job
    @behaviour AshStorage.Analyzer

    require Ash.Query

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def analyze(_path, _opts) do
      marked =
        AshStorage.AnalyzerPgTest.Blob
        |> Ash.Query.filter(pending_analyzers == true)
        |> Ash.count!(action: :read_blobs, authorize?: false)

      {:ok, %{"marked" => marked}}
    end
  end

  defmodule RaisingAnalyzer do
    @moduledoc false
    @behaviour AshStorage.Analyzer

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def analyze(_path, _opts), do: raise("analyzer raised")
  end

  # As a call to another process that does not answer in time
  defmodule ExitingAnalyzer do
    @moduledoc false
    @behaviour AshStorage.Analyzer

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def analyze(_path, _opts), do: exit(:no_answer)
  end

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      blob: AshStorage.AnalyzerPgTest.Blob,
      host: AshStorage.AnalyzerPgTest.Post
  end

  defmodule PolymorphicStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      blob: AshStorage.AnalyzerPgTest.Blob,
      tables: {"storage_blobs", "storage_polymorphic_attachments"},
      hosts: [{"analyzed_post", AshStorage.AnalyzerPgTest.PolymorphicPost}]
  end

  defmodule Post do
    @moduledoc false
    use AshStorage.Test.PgHost,
      storage: {AshStorage.AnalyzerPgTest.Blob, AshStorage.AnalyzerPgTest.Storage.Attachment},
      defaults: [:read, create: [:title]]

    require Ash.Query

    storage do
      has_one_attached :report do
        analyzer(AshStorage.Test.TestAnalyzer, analyze: :oban)
        analyzer(AshStorage.Test.FailingAnalyzer, analyze: :oban)
        analyzer(AshStorage.Test.ImageAnalyzer, analyze: :oban)
      end

      has_one_attached :tuned do
        analyzer({AshStorage.AnalyzerPgTest.OptsAnalyzer, mode: :fast, sizes: [small: 1]},
          analyze: :oban
        )
      end

      has_one_attached :plain

      has_one_attached :eager_report do
        analyzer(AshStorage.Test.TestAnalyzer)
        analyzer(AshStorage.Test.ImageAnalyzer)
        analyzer(AshStorage.AnalyzerPgTest.MarkProbeAnalyzer)
      end

      has_one_attached :probed do
        analyzer(:probe, AshStorage.AnalyzerPgTest.ProbeAnalyzer, analyze: :oban)
        analyzer(:timed_out, AshStorage.AnalyzerPgTest.ExitingAnalyzer, analyze: :oban)
      end

      has_one_attached :raised do
        analyzer(:raising, AshStorage.AnalyzerPgTest.RaisingAnalyzer, analyze: :oban)
        analyzer(AshStorage.Test.TestAnalyzer, analyze: :oban)
      end
    end

    actions do
      # Runs the analyzer job's scheduler and worker while the attach is
      # under way: after the file is stored, before the attachment row is
      # written
      update :attach_report_probed do
        require_atomic? false
        argument :report, :file, allow_nil?: false

        change attach_file(:report)

        change before_action(fn changeset, _context ->
                 marked =
                   AshStorage.AnalyzerPgTest.Blob
                   |> Ash.Query.filter(pending_analyzers == true)
                   |> Ash.count!(action: :read_blobs, authorize?: false)

                 AshOban.Test.schedule_and_run_triggers(
                   {AshStorage.AnalyzerPgTest.Blob, :run_pending_analyzers}
                 )

                 send(self(), {:probe, marked})
                 changeset
               end)
      end
    end
  end

  defmodule PolymorphicPost do
    @moduledoc false
    use AshStorage.Test.PgHost,
      storage:
        {AshStorage.AnalyzerPgTest.Blob, AshStorage.AnalyzerPgTest.PolymorphicStorage.Attachment},
      defaults: [:read, create: [:title]]

    storage do
      has_one_attached :summary do
        analyzer(AshStorage.Test.TestAnalyzer, analyze: :oban)
        analyzer({AshStorage.AnalyzerPgTest.OptsAnalyzer, mode: :slow}, analyze: :oban)
      end
    end

    actions do
      update :update_summary_blob do
        require_atomic? false
        argument :summary_blob_id, :string, allow_nil?: false

        change attach_blob(:summary, argument: :summary_blob_id)
      end
    end
  end

  defp attach!(host, name, content, opts \\ []) do
    record = Ash.create!(host, %{title: "post"})

    {:ok, %{blob: blob}} =
      Operations.attach(
        record,
        name,
        content,
        Keyword.merge([filename: "file.txt", content_type: "text/plain"], opts)
      )

    {record, blob}
  end

  defp reload!(blob), do: Ash.get!(Blob, blob.id)

  describe "run_analyzer/3" do
    test "a later success clears the reason of an earlier failure" do
      {_post, blob} = attach!(Post, :report, "one\ntwo")

      blob =
        put_analyzers!(blob, %{"test_analyzer" => %{"status" => "error", "error" => ":earlier"}})

      {:ok, blob} = Operations.run_analyzer(blob, :test_analyzer)

      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "complete"}
    end

    test "marks an analyzer as error on failure" do
      {_post, blob} = attach!(Post, :report, "some data")

      {:ok, blob} = Operations.run_analyzer(blob, :failing_analyzer)

      assert blob.ash_storage["analyzers"]["failing_analyzer"] == %{
               "status" => "error",
               "error" => ":analysis_failed"
             }
    end

    test "marks an analyzer as skipped when the content type is not accepted" do
      {_post, blob} = attach!(Post, :report, "not an image")

      {:ok, blob} = Operations.run_analyzer(blob, :image_analyzer)

      assert blob.ash_storage["analyzers"]["image_analyzer"]["status"] == "skipped"
    end

    test "two completions from one stale copy of the blob both land" do
      {_post, blob} = attach!(Post, :report, "hello world")

      # Both from the same snapshot of the row, one after the other
      {:ok, _} = Operations.run_analyzer(blob, :test_analyzer)
      {:ok, _} = Operations.run_analyzer(blob, :failing_analyzer)

      blob = reload!(blob)
      assert blob.ash_storage["analyzers"]["test_analyzer"]["status"] == "complete"
      assert blob.ash_storage["analyzers"]["failing_analyzer"]["status"] == "error"
      assert blob.analysis["test_analyzer"]["line_count"] == 1
    end

    test "reads the blob's entries from its stored row, not from the copy given" do
      {post, copy} = attach!(Post, :plain, "one")

      # attached since the copy was read
      link!(copy, post, :report)
      put_analyzers!(copy, %{"test_analyzer" => %{"status" => "pending"}})

      assert {:ok, blob} = Operations.run_analyzer(copy, :test_analyzer)
      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "complete"}
    end

    test "returns an error for an analyzer the blob has no entry for" do
      {_post, blob} = attach!(Post, :plain, "data")

      assert {:error, %AshStorage.Error.NotDeclared{} = error} =
               Operations.run_analyzer(blob, :test_analyzer)

      assert error.kind == :analyzer
      assert error.name == "test_analyzer"
      assert error.resource == blob.__struct__
      refute inspect(error) =~ blob.key
    end

    test "returns `Ash.Error.Query.NotFound` for a blob that is gone" do
      {_post, blob} = attach!(Post, :report, "data")
      gone = %{blob | id: Ash.UUID.generate()}

      assert {:error, %Ash.Error.Query.NotFound{resource: Blob}} =
               Operations.run_analyzer(gone, :test_analyzer)
    end

    test "leaves the caller's metadata as it is" do
      {_post, blob} = attach!(Post, :report, "hello", metadata: %{"custom" => "value"})

      {:ok, blob} = Operations.run_analyzer(blob, :test_analyzer)

      assert blob.metadata == %{"custom" => "value"}
      assert blob.analysis["test_analyzer"]["line_count"] == 1
    end

    test "runs an analyzer whatever its status" do
      {_post, blob} = attach!(Post, :report, "one")
      blob = put_analyzers!(blob, %{"test_analyzer" => %{"status" => "complete"}})

      {:ok, blob} = Operations.run_analyzer(blob, :test_analyzer)

      assert blob.analysis["test_analyzer"]["line_count"] == 1
    end
  end

  test "the migrating guide's loop runs again the analyzers of a blob analyzed before analysis" do
    {_post, blob} = attach!(Post, :report, "one\ntwo")
    {:ok, _} = Operations.run_analyzer(blob, :test_analyzer)
    # as a blob analyzed before the upgrade: its result in metadata only
    old = Ash.Seed.update!(reload!(blob), %{analysis: %{}, metadata: %{"line_count" => 2}})

    require Ash.Query

    Blob
    |> Ash.Query.filter(analysis == %{} and is_nil(variant_of_blob_id))
    |> Ash.stream!(authorize?: false)
    |> Enum.each(fn blob ->
      for {name, %{"status" => "complete"}} <- blob.ash_storage["analyzers"] || %{} do
        {:ok, _} = AshStorage.Operations.run_analyzer(blob, name, authorize?: false)
      end
    end)

    assert reload!(old).analysis == %{"test_analyzer" => %{"line_count" => 2}}
  end

  describe ":complete_analysis" do
    test "refuses an analyzer the blob has no entry for, and writes nothing" do
      {_post, blob} = attach!(Post, :report, "data")

      assert {:error, %Ash.Error.Invalid{errors: [error]}} =
               Ash.update(blob, %{analyzer: "unknown", status: "complete", result: %{"x" => 1}},
                 action: :complete_analysis
               )

      assert %Ash.Error.Changes.InvalidArgument{field: :analyzer} = error

      stored = reload!(blob)
      assert stored.ash_storage == blob.ash_storage
      assert stored.analysis == blob.analysis
    end

    test "an outcome other than complete keeps the analyzer's earlier result" do
      {_post, blob} = attach!(Post, :report, "one\ntwo")
      {:ok, blob} = Operations.run_analyzer(blob, :test_analyzer)
      assert %{"line_count" => 2} = result = blob.analysis["test_analyzer"]

      for {status, error} <- [{"error", "failed"}, {"skipped", nil}, {"stale", nil}] do
        assert {:ok, blob} =
                 Ash.update(blob, %{analyzer: "test_analyzer", status: status, error: error},
                   action: :complete_analysis
                 )

        assert blob.ash_storage["analyzers"]["test_analyzer"]["status"] == status
        assert blob.analysis["test_analyzer"] == result
        assert reload!(blob).analysis["test_analyzer"] == result
      end
    end

    test "two completions from one stale copy of the blob both land" do
      {_post, blob} = attach!(Post, :report, "data")

      assert {:ok, _} =
               Ash.update(
                 blob,
                 %{analyzer: "test_analyzer", status: "complete", result: %{"a" => 1}},
                 action: :complete_analysis
               )

      assert {:ok, _} =
               Ash.update(blob, %{analyzer: "failing_analyzer", status: "error", error: "failed"},
                 action: :complete_analysis
               )

      blob = reload!(blob)
      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "complete"}

      assert blob.ash_storage["analyzers"]["failing_analyzer"] == %{
               "status" => "error",
               "error" => "failed"
             }

      assert blob.ash_storage["analyzers"]["image_analyzer"] == %{"status" => "pending"}
      assert blob.analysis["test_analyzer"] == %{"a" => 1}
      assert blob.pending_analyzers
    end
  end

  describe "the analyzer job" do
    test "runs every pending analyzer of the blob" do
      {_post, blob} = attach!(Post, :report, "hello world")
      assert blob.pending_analyzers

      assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)

      blob = reload!(blob)
      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "complete"}
      assert blob.ash_storage["analyzers"]["failing_analyzer"]["status"] == "error"
      assert blob.ash_storage["analyzers"]["image_analyzer"] == %{"status" => "skipped"}
      assert blob.analysis["test_analyzer"]["line_count"] == 1
      refute blob.pending_analyzers
    end

    test "does nothing when no analyzer is pending" do
      {_post, blob} = attach!(Post, :report, "hello")

      blob =
        put_analyzers!(blob, %{
          "test_analyzer" => %{"status" => "complete"},
          "failing_analyzer" => %{"status" => "error", "error" => ":earlier"},
          "image_analyzer" => %{"status" => "skipped"}
        })

      {:ok, blob} = Ash.update(blob, %{}, action: :run_pending_analyzers)

      assert blob.ash_storage["analyzers"]["test_analyzer"]["status"] == "complete"
      # the analyzer did not run again
      refute Map.has_key?(blob.analysis, "test_analyzer")
    end

    test "clears pending_analyzers on a blob that has no pending entry" do
      {_post, blob} = attach!(Post, :report, "hello")

      # marked, with nothing pending, as a hand-made change could leave it
      put_analyzers!(blob, %{"test_analyzer" => %{"status" => "complete"}})
      assert reload!(blob).pending_analyzers

      assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)

      blob = reload!(blob)
      refute blob.pending_analyzers
      assert blob.ash_storage["analyzers"] == %{"test_analyzer" => %{"status" => "complete"}}
    end

    test "passes the declaration's options, atoms and all, to the analyzer" do
      {_post, blob} = attach!(Post, :tuned, "data")

      assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)

      assert reload!(blob).analysis["opts_analyzer"]["opts"] ==
               inspect(mode: :fast, sizes: [small: 1])
    end

    test "resolves an analyzer through a polymorphic attachment row" do
      {_post, blob} = attach!(PolymorphicPost, :summary, "a\nb")

      assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)

      blob = reload!(blob)
      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "complete"}
      assert blob.analysis["opts_analyzer"]["opts"] == inspect(mode: :slow)
    end

    test "marks an entry no declaration has any more as stale, and does not run it" do
      {post, blob} = attach!(Post, :plain, "hello")

      blob =
        blob
        |> put_analyzers!(pending_analyzers([:test_analyzer]))
        |> Ash.Seed.update!(%{pending_analyzers: true})

      AshOban.run_trigger(blob, :run_pending_analyzers)
      assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)

      blob = reload!(blob)
      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "stale"}
      refute blob.pending_analyzers
      refute Map.has_key?(blob.analysis, "test_analyzer")

      # declared on the record's other attachment, it runs
      link!(blob, post, :report)
      put_analyzers!(blob, pending_analyzers([:test_analyzer]))

      assert {:ok, blob} = Ash.update(reload!(blob), %{}, action: :run_pending_analyzers)
      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "complete"}
    end

    test "marks the entries of a detached blob as stale" do
      {post, blob} = attach!(Post, :report, "hello")
      {:ok, _} = Operations.detach(post, :report)

      {:ok, blob} = Ash.update(reload!(blob), %{}, action: :run_pending_analyzers)

      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "stale"}
      refute Map.has_key?(blob.analysis, "test_analyzer")
    end

    test "keeps pending_analyzers set while an analyzer remains pending" do
      {_post, blob} = attach!(Post, :report, "hello")

      {:ok, _} = Operations.run_analyzer(blob, :test_analyzer)
      assert reload!(blob).pending_analyzers

      {:ok, _} = Operations.run_analyzer(blob, :failing_analyzer)
      assert reload!(blob).pending_analyzers

      {:ok, _} = Operations.run_analyzer(blob, :image_analyzer)
      refute reload!(blob).pending_analyzers
    end
  end

  describe "an attach" do
    test "marks the blob for the job only with the attachment row, so a job run before finds nothing" do
      post = Ash.create!(Post, %{title: "post"})

      post =
        post
        |> Ash.Changeset.for_update(:attach_report_probed, %{
          report: plug_upload("one\ntwo", "file.txt")
        })
        |> Ash.update!()

      # no blob was marked for the job yet, so the scheduler had nothing to
      # start, and the entry is still pending
      assert_received {:probe, 0}

      blob = Ash.load!(post, report: :blob).report.blob
      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "pending"}
      assert blob.pending_analyzers

      assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)

      blob = reload!(blob)
      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "complete"}
      assert blob.analysis["test_analyzer"]["line_count"] == 2
      refute blob.pending_analyzers
    end

    test "does not mark the blob for the job when every analyzer is eager" do
      {_post, blob} = attach!(Post, :eager_report, "one")

      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "complete"}
      # an eager analyzer that does not take the file is skipped, not left
      # pending
      assert blob.ash_storage["analyzers"]["image_analyzer"] == %{"status" => "skipped"}
      # not even while the eager analyzers run
      assert blob.analysis["mark_probe_analyzer"]["marked"] == 0
      refute blob.pending_analyzers
      refute reload!(blob).pending_analyzers
    end

    test "of a blob the record already holds records no analyzer again" do
      {_post, blob} = attach!(Post, :plain, "data")
      other = Ash.create!(PolymorphicPost, %{title: "other"})
      id = signed_id(blob, PolymorphicPost, :summary)
      attach = &Ash.update!(&1, %{summary_blob_id: id}, action: :update_summary_blob)

      other = attach.(other)
      assert reload!(blob).ash_storage["analyzers"]["test_analyzer"] == %{"status" => "pending"}

      # no declaration applied for a while, so the job marked the entries
      blob =
        blob
        |> reload!()
        |> put_analyzers!(%{
          "test_analyzer" => %{"status" => "stale"},
          "opts_analyzer" => %{"status" => "stale"}
        })
        |> Ash.Seed.update!(%{pending_analyzers: false})

      attach.(other)

      blob = reload!(blob)
      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "stale"}
      refute blob.pending_analyzers
    end
  end

  describe "the analyzer job's transaction" do
    test "runs the analyzers outside a transaction, and keeps an outcome a later failure follows" do
      {_post, blob} = attach!(Post, :probed, "data")

      # the first analyzer completes, the second exits, which fails the job
      assert %{success: 0, discard: 1} = drain(Blob, :run_pending_analyzers)

      blob = reload!(blob)
      assert blob.analysis["probe"]["in_transaction"] == false
      assert blob.ash_storage["analyzers"]["probe"] == %{"status" => "complete"}
      assert blob.ash_storage["analyzers"]["timed_out"] == %{"status" => "pending"}
      assert blob.pending_analyzers
    end

    test "records an analyzer that raises, runs the others, and completes the job" do
      {_post, blob} = attach!(Post, :raised, "one\ntwo")

      capture_log(fn ->
        assert %{success: 1, failure: 0, discard: 0} = drain(Blob, :run_pending_analyzers)
      end)

      blob = reload!(blob)

      assert blob.ash_storage["analyzers"] == %{
               "raising" => %{"status" => "error", "error" => "analyzer raised"},
               "test_analyzer" => %{"status" => "complete"}
             }

      refute blob.pending_analyzers
    end
  end

  describe "a blob two attachments hold" do
    test "a second attach adds the analyzers the blob lacks and does not run the others again" do
      {_post, blob} = attach!(Post, :report, "one\ntwo")
      assert %{success: 1} = drain(Blob, :run_pending_analyzers)

      # the result of the first run, so a second run of TestAnalyzer would show
      blob =
        Ash.Seed.update!(reload!(blob), %{analysis: %{"test_analyzer" => %{"line_count" => 99}}})

      other = Ash.create!(PolymorphicPost, %{title: "other"})

      other
      |> Ash.Changeset.for_update(:update_summary_blob, %{
        summary_blob_id: signed_id(blob, PolymorphicPost, :summary)
      })
      |> Ash.update!()

      blob = reload!(blob)
      assert blob.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "complete"}
      assert blob.ash_storage["analyzers"]["opts_analyzer"] == %{"status" => "pending"}
      assert blob.pending_analyzers

      assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)

      blob = reload!(blob)
      assert blob.ash_storage["analyzers"]["opts_analyzer"] == %{"status" => "complete"}
      assert blob.analysis["test_analyzer"]["line_count"] == 99
    end

    test "an analyzer declared with different options by the two logs a warning" do
      {_post, blob} = attach!(Post, :tuned, "data")
      other = Ash.create!(PolymorphicPost, %{title: "other"})
      link!(blob, other, :summary)

      log =
        capture_log(fn ->
          assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)
        end)

      assert log =~ "#{"opts_analyzer"}"
      assert log =~ "declared differently"
      assert reload!(blob).ash_storage["analyzers"]["opts_analyzer"] == %{"status" => "complete"}
    end
  end
end
