defmodule AshStorage.AnalyzerPgTest do
  use AshStorage.RepoCase, async: false

  import AshStorage.Test.Helpers, only: [pending_analyzers: 1, put_analyzers!: 2]

  alias AshStorage.Operations
  alias AshStorage.Test.{PgBlob, PgPost}

  defp create_post!(title \\ "test post") do
    PgPost
    |> Ash.Changeset.for_create(:create, %{title: title})
    |> Ash.create!()
  end

  defp attach_with_analyzers!(post, content, opts) do
    {analyzers, opts} = Keyword.pop!(opts, :analyzers_map)
    {:ok, %{blob: blob}} = Operations.attach(post, :cover_image, content, opts)

    # The cover image declares no analyzers; the test sets the entries
    put_analyzers!(blob, analyzers)
  end

  describe "run_analyzer/3 on Postgres" do
    test "a later success clears the reason of an earlier failure" do
      post = create_post!()

      blob =
        attach_with_analyzers!(post, "one\ntwo",
          filename: "file.txt",
          content_type: "text/plain",
          analyzers_map: %{
            to_string(AshStorage.Test.TestAnalyzer) => %{
              "status" => "error",
              "error" => ":earlier",
              "opts" => %{}
            }
          }
        )

      {:ok, blob} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)

      assert blob.analyzers[to_string(AshStorage.Test.TestAnalyzer)] == %{
               "status" => "complete",
               "opts" => %{}
             }
    end

    test "atomically marks analyzer as error on failure" do
      post = create_post!()

      blob =
        attach_with_analyzers!(post, "some data",
          filename: "file.txt",
          content_type: "text/plain",
          analyzers_map: pending_analyzers([AshStorage.Test.FailingAnalyzer])
        )

      {:ok, updated_blob} =
        Operations.run_analyzer(blob, AshStorage.Test.FailingAnalyzer)

      assert updated_blob.analyzers[to_string(AshStorage.Test.FailingAnalyzer)]["status"] ==
               "error"

      assert updated_blob.analyzers[to_string(AshStorage.Test.FailingAnalyzer)] == %{
               "status" => "error",
               "error" => ":analysis_failed",
               "opts" => %{}
             }
    end

    test "marks analyzer as skipped when content type not accepted" do
      post = create_post!()

      blob =
        attach_with_analyzers!(post, "not an image",
          filename: "file.txt",
          content_type: "text/plain",
          analyzers_map: pending_analyzers([AshStorage.Test.ImageAnalyzer])
        )

      {:ok, updated_blob} =
        Operations.run_analyzer(blob, AshStorage.Test.ImageAnalyzer)

      assert updated_blob.analyzers[to_string(AshStorage.Test.ImageAnalyzer)]["status"] ==
               "skipped"
    end

    test "passes stored opts to analyzer" do
      post = create_post!()

      blob =
        attach_with_analyzers!(post, "hello world",
          filename: "hello.txt",
          content_type: "text/plain",
          analyzers_map:
            pending_analyzers([
              {AshStorage.Test.TestAnalyzer, %{"opts" => %{"include_word_count" => true}}}
            ])
        )

      {:ok, updated_blob} =
        Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)

      assert updated_blob.metadata["word_count"] == 2
      assert updated_blob.metadata["line_count"] == 1
    end

    test "concurrent analyzers don't clobber each other" do
      post = create_post!()

      blob =
        attach_with_analyzers!(post, "hello world",
          filename: "hello.txt",
          content_type: "text/plain",
          analyzers_map:
            pending_analyzers([AshStorage.Test.TestAnalyzer, AshStorage.Test.FailingAnalyzer])
        )

      # Run both analyzers sequentially (simulating concurrent AshOban jobs)
      {:ok, _} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)
      {:ok, _} = Operations.run_analyzer(blob, AshStorage.Test.FailingAnalyzer)

      # Re-fetch to see the combined result
      final_blob = Ash.get!(PgBlob, blob.id)

      assert final_blob.analyzers[to_string(AshStorage.Test.TestAnalyzer)]["status"] ==
               "complete"

      assert final_blob.analyzers[to_string(AshStorage.Test.FailingAnalyzer)]["status"] ==
               "error"

      assert final_blob.metadata["line_count"] == 1
    end

    test "returns error for unconfigured analyzer" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        Operations.attach(post, :cover_image, "data", filename: "f.txt")

      assert {:error, :analyzer_not_configured} =
               Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)
    end

    test "preserves existing metadata when merging" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        Operations.attach(post, :cover_image, "hello",
          filename: "hello.txt",
          content_type: "text/plain",
          metadata: %{"custom" => "value"}
        )

      # Add analyzers map
      {:ok, blob} =
        Ash.update(
          blob,
          %{
            analyzers: %{
              to_string(AshStorage.Test.TestAnalyzer) => %{
                "status" => "pending",
                "opts" => %{}
              }
            }
          },
          action: :update_metadata
        )

      {:ok, updated_blob} =
        Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)

      assert updated_blob.metadata["custom"] == "value"
      assert updated_blob.metadata["line_count"] == 1
    end
  end

  describe "run_pending_analyzers action" do
    test "runs all pending analyzers for a blob" do
      post = create_post!()

      blob =
        attach_with_analyzers!(post, "hello world",
          filename: "hello.txt",
          content_type: "text/plain",
          analyzers_map:
            pending_analyzers([AshStorage.Test.TestAnalyzer, AshStorage.Test.FailingAnalyzer])
        )

      {:ok, updated_blob} = Ash.update(blob, %{}, action: :run_pending_analyzers)

      assert updated_blob.analyzers[to_string(AshStorage.Test.TestAnalyzer)]["status"] ==
               "complete"

      assert updated_blob.analyzers[to_string(AshStorage.Test.FailingAnalyzer)]["status"] ==
               "error"

      assert updated_blob.metadata["line_count"] == 1
    end

    test "does nothing when no pending analyzers" do
      post = create_post!()

      blob =
        attach_with_analyzers!(post, "hello",
          filename: "hello.txt",
          content_type: "text/plain",
          analyzers_map: %{
            to_string(AshStorage.Test.TestAnalyzer) => %{
              "status" => "complete",
              "opts" => %{}
            }
          }
        )

      refute Map.has_key?(blob.metadata, "line_count")

      {:ok, updated_blob} = Ash.update(blob, %{}, action: :run_pending_analyzers)

      assert updated_blob.analyzers[to_string(AshStorage.Test.TestAnalyzer)]["status"] ==
               "complete"

      # the analyzer did not run again
      refute Map.has_key?(updated_blob.metadata, "line_count")
    end
  end

  describe "pending_analyzers flag" do
    test "pending_analyzers stays true while analyzers remain pending" do
      post = create_post!()

      blob =
        attach_with_analyzers!(post, "hello",
          filename: "hello.txt",
          content_type: "text/plain",
          analyzers_map:
            pending_analyzers([AshStorage.Test.TestAnalyzer, AshStorage.Test.FailingAnalyzer])
        )

      {:ok, blob} =
        Ash.update(blob, %{pending_analyzers: true}, action: :update_metadata)

      # Run only TestAnalyzer — FailingAnalyzer is still pending
      {:ok, _blob} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)

      blob = Ash.get!(PgBlob, blob.id)
      assert blob.pending_analyzers == true

      # Now run FailingAnalyzer — it errors, but both are now non-pending
      {:ok, _blob} = Operations.run_analyzer(blob, AshStorage.Test.FailingAnalyzer)

      blob = Ash.get!(PgBlob, blob.id)
      assert blob.pending_analyzers == false
    end
  end
end
