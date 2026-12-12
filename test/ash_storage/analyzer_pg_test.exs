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
  alias AshStorage.Test.{FailingAnalyzer, ImageAnalyzer, TestAnalyzer}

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
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage]

    require Ash.Query

    postgres do
      table "posts"
      repo(AshStorage.TestRepo)
    end

    storage do
      service({AshStorage.Service.Test, []})
      blob_resource(AshStorage.AnalyzerPgTest.Blob)
      attachment_resource(AshStorage.AnalyzerPgTest.Storage.Attachment)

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
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, create: [:title]]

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
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage]

    postgres do
      table "posts"
      repo(AshStorage.TestRepo)
    end

    storage do
      service({AshStorage.Service.Test, []})
      blob_resource(AshStorage.AnalyzerPgTest.Blob)
      attachment_resource(AshStorage.AnalyzerPgTest.PolymorphicStorage.Attachment)

      has_one_attached :summary do
        analyzer(AshStorage.Test.TestAnalyzer, analyze: :oban)
        analyzer({AshStorage.AnalyzerPgTest.OptsAnalyzer, mode: :slow}, analyze: :oban)
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, create: [:title]]

      update :update_summary_blob do
        require_atomic? false
        argument :summary_blob_id, :string, allow_nil?: false

        change attach_blob(:summary, argument: :summary_blob_id)
      end
    end
  end

  defp key(module), do: to_string(module)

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
        put_analyzers!(blob, %{key(TestAnalyzer) => %{"status" => "error", "error" => ":earlier"}})

      {:ok, blob} = Operations.run_analyzer(blob, TestAnalyzer)

      assert blob.analyzers[key(TestAnalyzer)] == %{"status" => "complete"}
    end

    test "marks an analyzer as error on failure" do
      {_post, blob} = attach!(Post, :report, "some data")

      {:ok, blob} = Operations.run_analyzer(blob, FailingAnalyzer)

      assert blob.analyzers[key(FailingAnalyzer)] == %{
               "status" => "error",
               "error" => ":analysis_failed"
             }
    end

    test "marks an analyzer as skipped when the content type is not accepted" do
      {_post, blob} = attach!(Post, :report, "not an image")

      {:ok, blob} = Operations.run_analyzer(blob, ImageAnalyzer)

      assert blob.analyzers[key(ImageAnalyzer)]["status"] == "skipped"
    end

    test "concurrent analyzers don't clobber each other" do
      {_post, blob} = attach!(Post, :report, "hello world")

      # Both from the same snapshot of the row, as two jobs would be
      {:ok, _} = Operations.run_analyzer(blob, TestAnalyzer)
      {:ok, _} = Operations.run_analyzer(blob, FailingAnalyzer)

      blob = reload!(blob)
      assert blob.analyzers[key(TestAnalyzer)]["status"] == "complete"
      assert blob.analyzers[key(FailingAnalyzer)]["status"] == "error"
      assert blob.metadata["line_count"] == 1
    end

    test "returns an error for an analyzer the blob has no entry for" do
      {_post, blob} = attach!(Post, :plain, "data")

      assert {:error, :analyzer_not_configured} = Operations.run_analyzer(blob, TestAnalyzer)
    end

    test "preserves existing metadata when merging" do
      {_post, blob} = attach!(Post, :report, "hello", metadata: %{"custom" => "value"})

      {:ok, blob} = Operations.run_analyzer(blob, TestAnalyzer)

      assert blob.metadata["custom"] == "value"
      assert blob.metadata["line_count"] == 1
    end

    test "runs an analyzer whatever its status" do
      {_post, blob} = attach!(Post, :report, "one")
      blob = put_analyzers!(blob, %{key(TestAnalyzer) => %{"status" => "complete"}})

      {:ok, blob} = Operations.run_analyzer(blob, TestAnalyzer)

      assert blob.metadata["line_count"] == 1
    end
  end

  describe "the analyzer job" do
    test "runs every pending analyzer of the blob" do
      {_post, blob} = attach!(Post, :report, "hello world")
      assert blob.pending_analyzers

      assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)

      blob = reload!(blob)
      assert blob.analyzers[key(TestAnalyzer)] == %{"status" => "complete"}
      assert blob.analyzers[key(FailingAnalyzer)]["status"] == "error"
      assert blob.analyzers[key(ImageAnalyzer)] == %{"status" => "skipped"}
      assert blob.metadata["line_count"] == 1
      refute blob.pending_analyzers
    end

    test "does nothing when no analyzer is pending" do
      {_post, blob} = attach!(Post, :report, "hello")

      blob =
        put_analyzers!(blob, %{
          key(TestAnalyzer) => %{"status" => "complete"},
          key(FailingAnalyzer) => %{"status" => "error", "error" => ":earlier"},
          key(ImageAnalyzer) => %{"status" => "skipped"}
        })

      {:ok, blob} = Ash.update(blob, %{}, action: :run_pending_analyzers)

      assert blob.analyzers[key(TestAnalyzer)]["status"] == "complete"
      # the analyzer did not run again
      refute Map.has_key?(blob.metadata, "line_count")
    end

    test "passes the declaration's options, atoms and all, to the analyzer" do
      {_post, blob} = attach!(Post, :tuned, "data")

      assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)

      assert reload!(blob).metadata["opts"] == inspect(mode: :fast, sizes: [small: 1])
    end

    test "resolves an analyzer through a polymorphic attachment row" do
      {_post, blob} = attach!(PolymorphicPost, :summary, "a\nb")

      assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)

      blob = reload!(blob)
      assert blob.analyzers[key(TestAnalyzer)] == %{"status" => "complete"}
      assert blob.metadata["opts"] == inspect(mode: :slow)
    end

    test "marks an entry no declaration has any more as stale, and does not run it" do
      {post, blob} = attach!(Post, :plain, "hello")

      blob =
        blob
        |> put_analyzers!(pending_analyzers([TestAnalyzer]))
        |> Ash.Seed.update!(%{pending_analyzers: true})

      AshOban.run_trigger(blob, :run_pending_analyzers)
      assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)

      blob = reload!(blob)
      assert blob.analyzers[key(TestAnalyzer)] == %{"status" => "stale"}
      refute blob.pending_analyzers
      refute Map.has_key?(blob.metadata, "line_count")

      # declared on the record's other attachment, it runs
      link!(blob, post, :report)
      put_analyzers!(blob, pending_analyzers([TestAnalyzer]))

      assert {:ok, blob} = Ash.update(reload!(blob), %{}, action: :run_pending_analyzers)
      assert blob.analyzers[key(TestAnalyzer)] == %{"status" => "complete"}
    end

    test "marks the entries of a detached blob as stale" do
      {post, blob} = attach!(Post, :report, "hello")
      {:ok, _} = Operations.detach(post, :report)

      {:ok, blob} = Ash.update(reload!(blob), %{}, action: :run_pending_analyzers)

      assert blob.analyzers[key(TestAnalyzer)] == %{"status" => "stale"}
      refute Map.has_key?(blob.metadata, "line_count")
    end

    test "keeps pending_analyzers set while an analyzer remains pending" do
      {_post, blob} = attach!(Post, :report, "hello")

      {:ok, _} = Operations.run_analyzer(blob, TestAnalyzer)
      assert reload!(blob).pending_analyzers

      {:ok, _} = Operations.run_analyzer(blob, FailingAnalyzer)
      assert reload!(blob).pending_analyzers

      {:ok, _} = Operations.run_analyzer(blob, ImageAnalyzer)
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
      assert blob.analyzers[key(TestAnalyzer)] == %{"status" => "pending"}
      assert blob.pending_analyzers

      assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)

      blob = reload!(blob)
      assert blob.analyzers[key(TestAnalyzer)] == %{"status" => "complete"}
      assert blob.metadata["line_count"] == 2
      refute blob.pending_analyzers
    end

    test "does not mark the blob for the job when every analyzer is eager" do
      {_post, blob} = attach!(Post, :eager_report, "one")

      assert blob.analyzers[key(TestAnalyzer)] == %{"status" => "complete"}
      refute blob.pending_analyzers
      refute reload!(blob).pending_analyzers
    end

    test "of a blob the record already holds records no analyzer again" do
      {_post, blob} = attach!(Post, :plain, "data")
      other = Ash.create!(PolymorphicPost, %{title: "other"})
      id = signed_id(blob, PolymorphicPost, :summary)
      attach = &Ash.update!(&1, %{summary_blob_id: id}, action: :update_summary_blob)

      other = attach.(other)
      assert reload!(blob).analyzers[key(TestAnalyzer)] == %{"status" => "pending"}

      # no declaration applied for a while, so the job marked the entries
      blob =
        blob
        |> reload!()
        |> put_analyzers!(%{
          key(TestAnalyzer) => %{"status" => "stale"},
          key(OptsAnalyzer) => %{"status" => "stale"}
        })
        |> Ash.Seed.update!(%{pending_analyzers: false})

      attach.(other)

      blob = reload!(blob)
      assert blob.analyzers[key(TestAnalyzer)] == %{"status" => "stale"}
      refute blob.pending_analyzers
    end
  end

  describe "a blob two attachments hold" do
    test "a second attach adds the analyzers the blob lacks and does not run the others again" do
      {_post, blob} = attach!(Post, :report, "one\ntwo")
      assert %{success: 1} = drain(Blob, :run_pending_analyzers)

      # the result of the first run, so a second run of TestAnalyzer would show
      blob = Ash.Seed.update!(reload!(blob), %{metadata: %{"line_count" => 99}})

      other = Ash.create!(PolymorphicPost, %{title: "other"})

      other
      |> Ash.Changeset.for_update(:update_summary_blob, %{
        summary_blob_id: signed_id(blob, PolymorphicPost, :summary)
      })
      |> Ash.update!()

      blob = reload!(blob)
      assert blob.analyzers[key(TestAnalyzer)] == %{"status" => "complete"}
      assert blob.analyzers[key(OptsAnalyzer)] == %{"status" => "pending"}
      assert blob.pending_analyzers

      assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)

      blob = reload!(blob)
      assert blob.analyzers[key(OptsAnalyzer)] == %{"status" => "complete"}
      assert blob.metadata["line_count"] == 99
    end

    test "an analyzer declared with different options by the two logs a warning" do
      {_post, blob} = attach!(Post, :tuned, "data")
      other = Ash.create!(PolymorphicPost, %{title: "other"})
      link!(blob, other, :summary)

      log =
        capture_log(fn ->
          assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)
        end)

      assert log =~ "#{key(OptsAnalyzer)}"
      assert log =~ "declared differently"
      assert reload!(blob).analyzers[key(OptsAnalyzer)] == %{"status" => "complete"}
    end
  end
end
