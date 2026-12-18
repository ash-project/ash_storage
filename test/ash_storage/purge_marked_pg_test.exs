defmodule AshStorage.PurgeMarkedPgTest do
  use AshStorage.RepoCase, async: false
  use Oban.Testing, repo: AshStorage.TestRepo

  import AshStorage.Test.Helpers, only: [worker: 2, source: 1]
  import ExUnit.CaptureLog

  alias AshStorage.Operations
  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.{PgBlob, PgPost}

  # A post with `content` attached as `:cover_image`, which has variants
  defp attached!(content) do
    post = Ash.create!(PgPost, %{title: content})

    {:ok, %{blob: blob}} =
      Operations.attach(post, :cover_image, content,
        filename: "#{content}.txt",
        content_type: "text/plain"
      )

    %{post: post, blob: blob, variants: Ash.load!(blob, :variants).variants}
  end

  # A blob with its file and no attachment row, in `state`
  defp seeded!(state, attrs \\ %{}) do
    key = AshStorage.generate_key()
    {:ok, _} = Store.upload(key, source("x"), Context.new([]))

    Ash.Seed.seed!(
      PgBlob,
      Map.merge(%{key: key, filename: "x.txt", service_name: "test", state: state}, attrs)
    )
  end

  defp mark!(blob), do: Ash.Seed.update!(blob, %{state: :purging})

  defp fail_deletes!(blob),
    do: Ash.Seed.update!(blob, %{service_name: "failing_delete"})

  defp reload(blob), do: Ash.get!(PgBlob, blob.id, action: :read_blobs)

  describe ":purge_blob" do
    test "refuses a blob an attachment row references, before the foreign key does" do
      %{blob: blob} = attached!("used")

      assert {:error, %Ash.Error.Invalid{errors: [%AshStorage.Error.PurgeRefused{} = refused]}} =
               Ash.destroy(blob, action: :purge_blob)

      assert refused.blob_id == blob.id
      assert refused.reason == :in_use

      assert Exception.message(refused) =~
               "AshStorage did not purge the blob #{inspect(blob.id)}: " <>
                 "an attachment row still references it"

      refute inspect(refused) =~ blob.key

      assert {:ok, _} = Ash.get(PgBlob, blob.id)
      assert Store.exists?(blob.key)
    end

    test "a blob that was put back is refused in the form that cancels a job" do
      blob = seeded!(:stored)

      # the copy a job was given while the blob was marked; the blob is put
      # back before the job runs, as an attach puts a marked variant back
      marked = mark!(blob)
      Ash.Seed.update!(marked, %{state: :stored})

      # the shape on which the AshOban worker cancels the job
      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} = stale]}} =
               Ash.destroy(marked, action: :purge_blob)

      assert stale.resource == PgBlob
      assert stale.filter == %{id: blob.id, state: :purging}

      assert reload(blob).state == :stored
      assert Store.exists?(blob.key)
    end

    test "puts a blob marked for purge that an attachment row references back to :stored" do
      %{post: post, blob: blob, variants: [_ | _] = variants} = attached!("marked")
      blob = mark!(blob)

      log =
        capture_log(fn ->
          assert {:error, _} = Ash.destroy(blob, action: :purge_blob)
        end)

      assert reload(blob).state == :stored
      assert Ash.load!(post, :cover_image).cover_image.blob_id == blob.id
      assert Store.exists?(blob.key)

      for variant <- variants do
        assert {:ok, _} = Ash.get(PgBlob, variant.id)
      end

      assert length(String.split(log, "AshStorage restored the blob")) == 2
    end

    test "inside a transaction the caller opened, fails it and leaves the blob marked" do
      %{blob: blob} = attached!("nested")
      blob = mark!(blob)

      log =
        capture_log(fn ->
          assert {:error, _} =
                   AshStorage.TestRepo.transaction(fn ->
                     {:error, error} = Ash.destroy(blob, action: :purge_blob)
                     error
                   end)
        end)

      assert reload(blob).state == :purging
      refute log =~ "are being executed"
      refute log =~ "restore"
    end
  end

  describe "purge_marked/2" do
    test "keeps a blob whose file can't be deleted, and purges it once the file can be" do
      blob = :purging |> seeded!() |> fail_deletes!()

      log =
        capture_log(fn ->
          assert {:ok, %{purged: 0, restored: 0, errors: [{id, _reason}]}} =
                   Operations.purge_marked(PgBlob)

          assert id == blob.id
        end)

      assert log =~ "could not purge the blob"
      assert reload(blob).state == :purging
      assert Store.exists?(blob.key)

      Ash.Seed.update!(blob, %{service_name: "test"})

      assert {:ok, %{purged: 1, errors: []}} = Operations.purge_marked(PgBlob)
      assert {:error, _} = Ash.get(PgBlob, blob.id)
      refute Store.exists?(blob.key)
    end

    # the `:raising` service raises from `delete/2`
    test "keeps and logs a blob whose service raises" do
      blob = :purging |> seeded!() |> Ash.Seed.update!(%{service_name: "raising"})

      log =
        capture_log(fn ->
          assert {:ok, %{purged: 0, restored: 0, errors: [{id, _reason}]}} =
                   Operations.purge_marked(PgBlob)

          assert id == blob.id
        end)

      assert [_] =
               log
               |> String.split("\n")
               |> Enum.filter(&(&1 =~ "could not purge the blob #{inspect(blob.id)}"))

      assert reload(blob).state == :purging
      assert Store.exists?(blob.key)
    end

    test "counts a purged, a restored and a failed blob apart" do
      # the failing blob comes first, so the others are tried after it
      failing =
        :purging
        |> seeded!(%{id: "00000000-0000-0000-0000-000000000001"})
        |> fail_deletes!()

      unused = seeded!(:purging)
      %{blob: used} = attached!("used")
      used = mark!(used)

      capture_log(fn ->
        assert {:ok, %{purged: 1, restored: 1, errors: [{id, _reason}]}} =
                 Operations.purge_marked(PgBlob)

        assert id == failing.id
      end)

      assert {:error, _} = Ash.get(PgBlob, unused.id)
      assert reload(used).state == :stored
      assert reload(failing).state == :purging
    end
  end

  describe "the :purge_blob trigger" do
    test "puts a referenced blob back to :stored, and its scheduler leaves it alone after" do
      %{post: post, blob: blob} = attached!("triggered")
      blob = mark!(blob)

      capture_log(fn ->
        AshOban.Test.schedule_and_run_triggers({PgBlob, :purge_blob})
      end)

      assert reload(blob).state == :stored
      assert Ash.load!(post, :cover_image).cover_image.blob_id == blob.id
      assert Store.exists?(blob.key)

      AshOban.schedule(PgBlob, :purge_blob)
      refute_enqueued(worker: worker(PgBlob, :purge_blob))
    end

    # What AshOban puts in the context of the action its job runs
    @job_context %{private: %{ash_oban?: true}}

    test "run as its job, the action refuses a blob that is not marked, and keeps it" do
      blob = seeded!(:stored)

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} = stale]}} =
               Ash.destroy(blob, action: :purge_blob, context: @job_context)

      assert stale.filter == %{id: blob.id, state: :purging}
      assert reload(blob).state == :stored
      assert Store.exists?(blob.key)
    end

    test "run as its job, the action purges a marked blob" do
      blob = mark!(seeded!(:stored))

      assert :ok = Ash.destroy(blob, action: :purge_blob, context: @job_context)

      assert {:error, _} = Ash.get(PgBlob, blob.id, action: :read_blobs)
      refute Store.exists?(blob.key)
    end

    test "called any other way, the action purges a blob that is not marked" do
      blob = seeded!(:stored)

      assert :ok = Ash.destroy(blob, action: :purge_blob)

      assert {:error, _} = Ash.get(PgBlob, blob.id, action: :read_blobs)
      refute Store.exists?(blob.key)
    end
  end
end
