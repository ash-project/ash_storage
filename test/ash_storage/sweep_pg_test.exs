defmodule AshStorage.SweepPgTest do
  # `Operations.sweep/2` on Postgres, where the query finds the unattached
  # blobs through the `sweepable` calculation
  use AshStorage.RepoCase, async: false
  use Oban.Testing, repo: AshStorage.TestRepo

  import AshStorage.Test.Helpers, only: [drain: 2, worker: 2]

  alias AshStorage.Operations
  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: Store

  defmodule Tenanted do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      multitenancy: :attribute,
      host: AshStorage.SweepPgTest.TenantedPost
  end

  defmodule Triggered do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.SweepPgTest.TriggeredPost,
      oban: [triggers: [:purge_blob]]
  end

  defmodule Plain do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.SweepPgTest.PlainPost
  end

  defmodule SweepOnly do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.SweepPgTest.SweepOnlyPost,
      oban: [triggers: [:sweep_blob]]
  end

  defmodule Late do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.SweepPgTest.LatePost
  end

  defmodule TenantedPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage]

    postgres do
      table "posts"
      repo(AshStorage.TestRepo)
    end

    multitenancy do
      strategy :attribute
      attribute :org_id
    end

    storage do
      service({AshStorage.Service.Test, []})
      blob_resource(AshStorage.SweepPgTest.Tenanted.Blob)
      attachment_resource(AshStorage.SweepPgTest.Tenanted.Attachment)

      has_one_attached(:cover)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
      attribute :org_id, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]
    end
  end

  for {post, storage} <- [
        TriggeredPost: Triggered,
        LatePost: Late,
        PlainPost: Plain,
        SweepOnlyPost: SweepOnly
      ] do
    defmodule Module.concat(__MODULE__, post) do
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
        blob_resource(Module.concat(storage, Blob))
        attachment_resource(Module.concat(storage, Attachment))

        has_one_attached(:cover)
      end

      attributes do
        uuid_primary_key :id
        attribute :title, :string, allow_nil?: false, public?: true
      end

      actions do
        defaults [:read, :destroy, create: [:title]]
      end
    end
  end

  alias __MODULE__.{
    Late,
    LatePost,
    Plain,
    PlainPost,
    SweepOnly,
    Tenanted,
    TenantedPost,
    Triggered
  }

  alias AshStorage.Test.{PgBlob, PgPost}

  # A blob with its file and no attachment row, past the grace period
  defp aged!(resource, attrs \\ %{}) do
    key = AshStorage.generate_key()
    :ok = Store.upload(key, "x", Context.new([]))
    past = DateTime.add(DateTime.utc_now(), -3, :day)

    Ash.Seed.seed!(
      resource,
      Map.merge(
        %{
          key: key,
          filename: "x.txt",
          service_name: Store,
          state: :stored,
          inserted_at: past,
          updated_at: past
        },
        attrs
      )
    )
  end

  defp link!(attachment_resource, post, blob, attrs \\ %{}) do
    Ash.Seed.seed!(
      attachment_resource,
      Map.merge(%{name: "cover", single: true, post_id: post.id, blob_id: blob.id}, attrs)
    )
  end

  defp reread(blob, opts \\ []),
    do: Ash.get(blob.__struct__, blob.id, [action: :read_blobs, authorize?: false] ++ opts)

  test "sweeps the tenant in its options, by attribute" do
    [one, two] = ["org-one", "org-two"]
    post = Ash.Seed.seed!(TenantedPost, %{title: "t", org_id: one})
    kept = aged!(Tenanted.Blob, %{org_id: one})
    link!(Tenanted.Attachment, post, kept, %{org_id: one})
    swept = aged!(Tenanted.Blob, %{org_id: one})
    other = aged!(Tenanted.Blob, %{org_id: two})

    assert {:ok, %{unattached: 1}} = Operations.sweep(Tenanted.Blob, tenant: one, dry_run?: true)

    assert {:ok, %{unattached: 1, marked: 1, purged: 1}} =
             Operations.sweep(Tenanted.Blob, tenant: one)

    assert {:error, _} = reread(swept, tenant: one)
    assert {:ok, _} = reread(kept, tenant: one)
    assert {:ok, _} = reread(other, tenant: two)
  end

  test "counts a blob's age from its updated_at" do
    blob = aged!(Triggered.Blob)
    Ash.Seed.update!(blob, %{updated_at: DateTime.utc_now()})

    assert {:ok, %{unattached: 0}} = Operations.sweep(Triggered.Blob, dry_run?: true)
  end

  test "with a :purge_blob trigger, marks the blob and leaves it to the job" do
    blob = aged!(Triggered.Blob)

    assert {:ok, %{marked: 1, purged: 0}} = Operations.sweep(Triggered.Blob)
    assert {:ok, %{state: :purging}} = reread(blob)
    assert_enqueued(worker: worker(Triggered.Blob, :purge_blob))

    assert %{failure: 0} = drain(Triggered.Blob, :purge_blob)
    assert {:error, _} = reread(blob)
    refute Store.exists?(blob.key)
  end

  test "a dry run counts neither a variant nor a blob already marked as unattached" do
    post = Ash.Seed.seed!(PlainPost, %{title: "p"})
    source = aged!(Plain.Blob)
    link!(Plain.Attachment, post, source)
    aged!(Plain.Blob, %{variant_of_blob_id: source.id, variant_name: "v", variant_digest: "d"})
    aged!(Plain.Blob, %{state: :purging})

    assert {:ok, %{purging: 1, unattached: 0}} = Operations.sweep(Plain.Blob, dry_run?: true)
  end

  test ":sweep_blob leaves a variant past the grace period as it is" do
    source = aged!(Plain.Blob)

    variant =
      aged!(Plain.Blob, %{variant_of_blob_id: source.id, variant_name: "v", variant_digest: "d"})

    assert {:ok, _} = Ash.update(variant, %{}, action: :sweep_blob, authorize?: false)
    assert {:ok, %{state: :stored}} = reread(variant)
  end

  test "an old variant row that is not ready is not swept; it goes with its source" do
    # a source that no attachment row references
    source = aged!(Plain.Blob)

    variants =
      for status <- [:pending, :processing, :failed] do
        variant =
          aged!(Plain.Blob, %{
            variant_of_blob_id: source.id,
            variant_name: "v_#{status}",
            variant_digest: "d",
            variant_status: status,
            state: :pending
          })

        assert {:ok, _} = Ash.update(variant, %{}, action: :sweep_blob, authorize?: false)
        assert {:ok, %{state: :pending, variant_status: ^status}} = reread(variant)
        variant
      end

    assert {:ok, %{unattached: 1}} = Operations.sweep(Plain.Blob, dry_run?: true)
    assert {:ok, %{purged: 1}} = Operations.sweep(Plain.Blob)

    for blob <- [source | variants] do
      assert {:error, _} = reread(blob)
      refute Store.exists?(blob.key)
    end
  end

  test "takes at most :limit blobs, oldest first" do
    # Written out of age order, with ids in the order written, so that a read
    # in the table's order or the primary key's does not give the oldest
    # first: neither the first three nor the last three are the three oldest
    blobs =
      for {hours, i} <- Enum.with_index([80, 120, 90, 130, 100, 110]) do
        id = "00000000-0000-4000-8000-00000000000#{i}"
        updated_at = DateTime.add(DateTime.utc_now(), -hours, :hour)
        {hours, aged!(Plain.Blob, %{id: id, updated_at: updated_at})}
      end

    assert {:ok, %{unattached: 3, purged: 3}} = Operations.sweep(Plain.Blob, limit: 3)

    for {hours, blob} <- blobs do
      if hours >= 110,
        do: assert({:error, _} = reread(blob)),
        else: assert({:ok, _} = reread(blob))
    end
  end

  test ":sweep_blob without a :purge_blob trigger purges the blob itself" do
    blob = aged!(Plain.Blob)

    assert {:ok, _} = Ash.update(blob, %{}, action: :sweep_blob, authorize?: false)
    assert {:error, _} = reread(blob)
    refute Store.exists?(blob.key)
  end

  test "the :sweep_blob trigger's scheduler enqueues an old unattached blob only; its job marks it for the purge job" do
    post = Ash.create!(PgPost, %{title: "kept"})
    {:ok, %{blob: attached}} = Operations.attach(post, :cover_image, "x", filename: "x.txt")
    past = DateTime.add(DateTime.utc_now(), -3, :day)

    for blob <- [attached | Ash.load!(attached, :variants).variants],
        do: Ash.Seed.update!(blob, %{updated_at: past})

    swept = aged!(PgBlob)
    aged!(PgBlob, %{updated_at: DateTime.utc_now()})

    perform_job(AshOban.Info.oban_trigger(PgBlob, :sweep_blob).scheduler, %{})

    assert [job] = all_enqueued(worker: worker(PgBlob, :sweep_blob))
    assert job.args["primary_key"] == %{"id" => swept.id}

    assert %{success: 1, failure: 0} = drain(PgBlob, :sweep_blob)
    assert {:ok, %{state: :purging}} = reread(swept)
    assert_enqueued(worker: worker(PgBlob, :purge_blob), args: %{primary_key: %{id: swept.id}})

    assert %{failure: 0} = drain(PgBlob, :purge_blob)
    assert {:error, _} = reread(swept)
    refute Store.exists?(swept.key)
    assert {:ok, %{state: :stored}} = reread(attached)
  end

  test "a :sweep_blob job without a :purge_blob trigger purges the blob itself" do
    blob = aged!(SweepOnly.Blob)

    perform_job(AshOban.Info.oban_trigger(SweepOnly.Blob, :sweep_blob).scheduler, %{})

    assert %{success: 1, failure: 0} = drain(SweepOnly.Blob, :sweep_blob)
    assert {:error, _} = reread(blob)
    refute Store.exists?(blob.key)
  end

  # The calculation asks for the attachment resources each time a query is
  # built, so one defined after the first query keeps its blob in the next
  test "an attachment resource defined after a sweep keeps the blobs it references" do
    on_exit(fn ->
      attachment = AshStorage.SweepPgTest.LateLater.Attachment

      for module <- [
            AshStorage.Registry.marker(attachment),
            attachment,
            Module.concat(Inspect, attachment),
            AshStorage.SweepPgTest.LateLater
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    blob = aged!(Late.Blob)
    assert {:ok, %{unattached: 1}} = Operations.sweep(Late.Blob, dry_run?: true)

    TestRepo.query!("""
    CREATE TABLE late_attachments (
      id uuid PRIMARY KEY,
      name text NOT NULL,
      blob_id uuid NOT NULL REFERENCES storage_blobs (id),
      post_id uuid,
      single boolean,
      inserted_at timestamp NOT NULL DEFAULT now()
    )
    """)

    Code.compile_string("""
    defmodule AshStorage.SweepPgTest.LateLater do
      use AshStorage.Test.StorageResources,
        data_layer: :postgres,
        blob: AshStorage.SweepPgTest.Late.Blob,
        host: AshStorage.SweepPgTest.LatePost,
        tables: {"storage_blobs", "late_attachments"}
    end
    """)

    post = Ash.Seed.seed!(LatePost, %{title: "late"})
    link!(AshStorage.SweepPgTest.LateLater.Attachment, post, blob)

    assert {:ok, %{unattached: 0}} = Operations.sweep(Late.Blob, dry_run?: true)
  end
end
