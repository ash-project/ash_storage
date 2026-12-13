defmodule AshStorage.TenantServicesPgTest do
  # The jobs of the four triggers reach the tenant's root of a service
  # whose options come from the tenant, under attribute multitenancy
  use AshStorage.RepoCase, async: false

  import AshStorage.Test.Helpers, only: [drain: 2, worker: 2]
  use Oban.Testing, repo: AshStorage.TestRepo

  require Ecto.Query

  alias AshStorage.Operations

  use AshStorage.Test.StorageResources,
    data_layer: :postgres,
    multitenancy: :attribute,
    # a job without a tenant reads the row, and takes the tenant from it
    global?: true,
    host: AshStorage.TenantServicesPgTest.Post,
    services: [
      disk: {AshStorage.Service.Disk, tenant_opts: &AshStorage.TenantServicesPgTest.disk_opts/1}
    ],
    oban: [triggers: [:purge_blob, :generate_variant, :run_pending_analyzers, :sweep_blob]]

  alias __MODULE__.Blob

  def disk_opts(tenant) do
    [
      root: Path.join([System.tmp_dir!(), "ash_storage_tenant_services_pg", tenant]),
      base_url: "/files/#{tenant}"
    ]
  end

  defmodule Post do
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
      service(:disk)
      blob_resource(AshStorage.TenantServicesPgTest.Blob)
      attachment_resource(AshStorage.TenantServicesPgTest.Attachment)

      has_one_attached :report do
        analyzer(AshStorage.Test.TestAnalyzer, analyze: :oban)
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :oban)
      end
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

  setup do
    File.rm_rf!(Path.join(System.tmp_dir!(), "ash_storage_tenant_services_pg"))

    on_exit(fn ->
      File.rm_rf!(Path.join(System.tmp_dir!(), "ash_storage_tenant_services_pg"))
    end)

    tenant = Ash.UUID.generate()
    %{tenant: tenant, post: Ash.create!(Post, %{title: "jobs"}, tenant: tenant)}
  end

  defp in_root?(tenant, key), do: File.exists?(Path.join(disk_opts(tenant)[:root], key))

  defp attach!(post, tenant) do
    {:ok, %{blob: blob}} =
      Operations.attach(post, :report, "one\ntwo",
        filename: "r.txt",
        content_type: "text/plain",
        tenant: tenant
      )

    assert in_root?(tenant, blob.key)
    blob
  end

  defp reread(blob, tenant), do: Ash.get(Blob, blob.id, tenant: tenant, authorize?: false)

  test "the analyzer job reads the file from the tenant's root", %{post: post, tenant: tenant} do
    blob = attach!(post, tenant)

    assert [job] = all_enqueued(worker: worker(Blob, :run_pending_analyzers))
    assert job.args["tenant"] == tenant
    assert %{success: 1, failure: 0} = drain(Blob, :run_pending_analyzers)

    {:ok, blob} = reread(blob, tenant)
    assert blob.analysis["test_analyzer"]["line_count"] == 2
  end

  test "the variant job writes the variant to the tenant's root", %{post: post, tenant: tenant} do
    blob = attach!(post, tenant)

    assert %{success: 1, failure: 0} = drain(Blob, :generate_variant)

    assert [variant] = Ash.load!(blob, :variants, tenant: tenant, authorize?: false).variants
    assert variant.service_name == "disk"
    assert in_root?(tenant, variant.key)
  end

  test "the purge job deletes from the tenant's root", %{post: post, tenant: tenant} do
    blob = attach!(post, tenant)

    {:ok, _} = Operations.purge(post, :report, tenant: tenant)

    assert [job] = all_enqueued(worker: worker(Blob, :purge_blob))
    assert job.args["tenant"] == tenant
    assert %{success: 1, failure: 0} = drain(Blob, :purge_blob)

    assert {:error, _} = reread(blob, tenant)
    refute in_root?(tenant, blob.key)
  end

  test "the purge job without a tenant takes the row's", %{post: post, tenant: tenant} do
    blob = attach!(post, tenant)

    {:ok, _} = Operations.purge(post, :report, tenant: tenant)
    assert [job] = all_enqueued(worker: worker(Blob, :purge_blob))

    # the same job, with no tenant in it
    {1, _} =
      AshStorage.TestRepo.update_all(
        Ecto.Query.where(Oban.Job, id: ^job.id),
        set: [args: Map.delete(job.args, "tenant")]
      )

    assert %{success: 1, failure: 0} = drain(Blob, :purge_blob)

    assert {:error, _} = reread(blob, tenant)
    refute in_root?(tenant, blob.key)
  end

  test "the sweep job marks the blob for the purge job, which deletes from the tenant's root",
       %{post: post, tenant: tenant} do
    blob = attach!(post, tenant)
    {:ok, _} = Operations.detach(post, :report, tenant: tenant)
    {:ok, blob} = reread(blob, tenant)
    past = DateTime.add(DateTime.utc_now(), -3, :day)
    Ash.Seed.update!(blob, %{inserted_at: past, updated_at: past}, tenant: tenant)

    perform_job(AshOban.Info.oban_trigger(Blob, :sweep_blob).scheduler, %{})
    assert [_job] = all_enqueued(worker: worker(Blob, :sweep_blob))
    assert %{success: 1, failure: 0} = drain(Blob, :sweep_blob)
    assert %{success: 1, failure: 0} = drain(Blob, :purge_blob)

    assert {:error, _} = reread(blob, tenant)
    refute in_root?(tenant, blob.key)
  end
end
