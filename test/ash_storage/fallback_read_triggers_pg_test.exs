defmodule AshStorage.FallbackReadTriggersPgTest do
  # AshOban triggers without a `read_action`, on a blob resource that declares
  # no read: they read through the primary `:read` AshStorage adds, whose
  # keyset pagination AshOban needs, and the three jobs run end to end
  use AshStorage.RepoCase, async: false
  use Oban.Testing, repo: AshStorage.TestRepo

  import AshStorage.Test.Helpers, only: [drain: 2, worker: 2]

  alias AshStorage.Operations
  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: Store

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.FallbackReadTriggersPgTest.Storage.Post,
      oban: [
        triggers: [:purge_blob, :run_pending_variants, :run_pending_analyzers],
        read_action: nil
      ]

    defmodule Post do
      @moduledoc false
      use AshStorage.Test.PgPostResource,
        storage:
          {AshStorage.FallbackReadTriggersPgTest.Storage.Blob,
           AshStorage.FallbackReadTriggersPgTest.Storage.Attachment}
    end
  end

  alias __MODULE__.Storage.{Blob, Post}

  @analyzer to_string(AshStorage.Test.TestAnalyzer)

  test "the triggers read through the fallback read" do
    assert Enum.map(AshOban.Info.oban_triggers(Blob), &{&1.name, &1.read_action}) == [
             purge_blob: :read,
             run_pending_variants: :read,
             run_pending_analyzers: :read
           ]
  end

  test "the analyzer, variant and purge jobs run" do
    post = Ash.create!(Post, %{title: "fallback"})

    {:ok, %{blob: blob}} =
      Operations.attach(post, :report, "one\ntwo", filename: "r.txt", content_type: "text/plain")

    assert_enqueued(worker: worker(Blob, :run_pending_analyzers))
    assert %{failure: 0, success: 1} = drain(Blob, :run_pending_analyzers)
    assert Ash.get!(Blob, blob.id).analyzers[@analyzer]["status"] == "complete"

    assert_enqueued(worker: worker(Blob, :run_pending_variants))
    assert %{failure: 0, success: 1} = drain(Blob, :run_pending_variants)

    variants = Ash.load!(blob, :variants).variants
    assert "oban_upper" in Enum.map(variants, & &1.variant_name)

    Ash.destroy!(post)

    assert_enqueued(worker: worker(Blob, :purge_blob))
    assert %{failure: 0, success: 1} = drain(Blob, :purge_blob)

    for blob <- [blob | variants] do
      assert {:error, _} = Ash.get(Blob, blob.id)
      refute Store.exists?(blob.key)
    end
  end

  test "the scheduler finds a blob awaiting its purge through the fallback read" do
    key = "fallback/" <> AshStorage.generate_key()
    :ok = Store.upload(key, "x", Context.new([]))

    blob =
      Ash.Seed.seed!(Blob, %{
        key: key,
        filename: "x.txt",
        service_name: AshStorage.Service.Test,
        pending_purge: true
      })

    AshOban.Test.schedule_and_run_triggers(Blob)

    assert {:error, _} = Ash.get(Blob, blob.id)
    refute Store.exists?(key)
  end
end
