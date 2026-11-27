defmodule AshStorage.AnalyzerWriteBackPgTest do
  # A background analyzer's `write_attributes` written by its job to a host
  # with policies, and the write's failure recorded atomically next to other
  # analyzers' entries.
  use AshStorage.RepoCase, async: false
  use Oban.Testing, repo: AshStorage.TestRepo

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store

  @moduletag :oban

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered? true
    end
  end

  # Jobs run without an actor: the triggers have no actor persister
  defmodule Blob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.AnalyzerWriteBackPgTest.Domain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage.BlobResource, AshOban]

    postgres do
      table "storage_blobs"
      repo(AshStorage.TestRepo)
    end

    blob do
    end

    oban do
      triggers do
        trigger :run_pending_analyzers do
          action :run_pending_analyzers
          read_action :read
          where expr(pending_analyzers == true)
          scheduler_cron("* * * * *")
          max_attempts(1)
          scheduler_module_name(AshStorage.AnalyzerWriteBackPgTest.Blob.AnalyzersScheduler)
          worker_module_name(AshStorage.AnalyzerWriteBackPgTest.Blob.AnalyzersWorker)
        end
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  for {host, bypass?} <- [GuardedPost: true, LockedPost: false] do
    attachment = Module.concat(__MODULE__, "#{host}Attachment")
    host = Module.concat(__MODULE__, host)

    defmodule attachment do
      @moduledoc false
      use Ash.Resource,
        domain: AshStorage.AnalyzerWriteBackPgTest.Domain,
        data_layer: AshPostgres.DataLayer,
        extensions: [AshStorage.AttachmentResource]

      postgres do
        table "storage_attachments"
        repo(AshStorage.TestRepo)
      end

      attachment do
        blob_resource(AshStorage.AnalyzerWriteBackPgTest.Blob)
        belongs_to_resource(:post, host)
      end

      attributes do
        uuid_primary_key :id
      end
    end

    # A host only an actor may read or change; with the bypass, the library's
    # calls are allowed too
    defmodule host do
      @moduledoc false
      use Ash.Resource,
        domain: AshStorage.AnalyzerWriteBackPgTest.Domain,
        data_layer: AshPostgres.DataLayer,
        authorizers: [Ash.Policy.Authorizer],
        extensions: [AshStorage]

      postgres do
        table "posts"
        repo(AshStorage.TestRepo)
      end

      storage do
        service({AshStorage.Service.Test, []})
        blob_resource(AshStorage.AnalyzerWriteBackPgTest.Blob)
        attachment_resource(attachment)

        has_one_attached :report do
          analyzer(AshStorage.Test.TestAnalyzer,
            analyze: :oban,
            write_attributes: [line_count: :line_count]
          )
        end
      end

      policies do
        if bypass? do
          bypass AshStorage.Checks.AshStorageInteraction do
            authorize_if always()
          end
        end

        policy always() do
          authorize_if actor_present()
        end
      end

      attributes do
        uuid_primary_key :id
        attribute :title, :string, allow_nil?: false, public?: true
        attribute :line_count, :integer
      end

      actions do
        defaults [:read, create: [:title]]
      end
    end
  end

  # Fails the write-back inside the host update's transaction
  defmodule RefuseInBeforeAction do
    @moduledoc false
    use Ash.Resource.Change

    @impl true
    def change(%{action: %{name: :write_analyzer_attributes}} = changeset, _opts, _context) do
      Ash.Changeset.before_action(changeset, fn changeset ->
        Ash.Changeset.add_error(changeset, "refused in before_action")
      end)
    end

    def change(changeset, _opts, _context), do: changeset
  end

  defmodule HookedAttachment do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.AnalyzerWriteBackPgTest.Domain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage.AttachmentResource]

    postgres do
      table "storage_attachments"
      repo(AshStorage.TestRepo)
    end

    attachment do
      blob_resource(AshStorage.AnalyzerWriteBackPgTest.Blob)
      belongs_to_resource(:post, AshStorage.AnalyzerWriteBackPgTest.HookedPost)
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule HookedPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.AnalyzerWriteBackPgTest.Domain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage]

    postgres do
      table "posts"
      repo(AshStorage.TestRepo)
    end

    storage do
      service({AshStorage.Service.Test, []})
      blob_resource(AshStorage.AnalyzerWriteBackPgTest.Blob)
      attachment_resource(AshStorage.AnalyzerWriteBackPgTest.HookedAttachment)

      has_one_attached :report do
        analyzer(AshStorage.Test.TestAnalyzer,
          analyze: :oban,
          write_attributes: [line_count: :line_count]
        )
      end
    end

    changes do
      change AshStorage.AnalyzerWriteBackPgTest.RefuseInBeforeAction, on: [:update]
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
      attribute :line_count, :integer
    end

    actions do
      defaults [:read, create: [:title]]
    end
  end

  # Blob, attachment and host rows in a tenant, without policies
  defmodule TenantBlob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.AnalyzerWriteBackPgTest.Domain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage.BlobResource, AshOban]

    postgres do
      table "storage_blobs"
      repo(AshStorage.TestRepo)
    end

    multitenancy do
      strategy :attribute
      attribute :org_id
    end

    blob do
    end

    oban do
      triggers do
        trigger :run_pending_analyzers do
          action :run_pending_analyzers
          read_action :read
          where expr(pending_analyzers == true)
          scheduler_cron("* * * * *")
          max_attempts(1)
          scheduler_module_name(AshStorage.AnalyzerWriteBackPgTest.TenantBlob.AnalyzersScheduler)
          worker_module_name(AshStorage.AnalyzerWriteBackPgTest.TenantBlob.AnalyzersWorker)
        end
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :org_id, :string, allow_nil?: false, public?: true
    end
  end

  defmodule TenantAttachment do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.AnalyzerWriteBackPgTest.Domain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage.AttachmentResource]

    postgres do
      table "storage_attachments"
      repo(AshStorage.TestRepo)
    end

    multitenancy do
      strategy :attribute
      attribute :org_id
    end

    attachment do
      blob_resource(AshStorage.AnalyzerWriteBackPgTest.TenantBlob)
      belongs_to_resource(:post, AshStorage.AnalyzerWriteBackPgTest.TenantPost)
    end

    attributes do
      uuid_primary_key :id
      attribute :org_id, :string, allow_nil?: false, public?: true
    end
  end

  defmodule TenantPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.AnalyzerWriteBackPgTest.Domain,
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
      blob_resource(AshStorage.AnalyzerWriteBackPgTest.TenantBlob)
      attachment_resource(AshStorage.AnalyzerWriteBackPgTest.TenantAttachment)

      has_one_attached :report do
        analyzer(AshStorage.Test.TestAnalyzer,
          analyze: :oban,
          write_attributes: [line_count: :line_count]
        )
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
      attribute :org_id, :string, allow_nil?: false, public?: true
      attribute :line_count, :integer
    end

    actions do
      defaults [:read, create: [:title]]
    end
  end

  alias __MODULE__.{GuardedPost, HookedPost, LockedPost, TenantBlob, TenantPost}

  @actor %{id: "writer"}
  @analyzer to_string(AshStorage.Test.TestAnalyzer)

  setup do
    Store.reset!()
    :ok
  end

  defp run_job!(host) do
    post = Ash.create!(host, %{title: "job"}, actor: @actor)

    {:ok, %{blob: blob}} =
      Operations.attach(post, :report, "one\ntwo\nthree",
        filename: "r.txt",
        content_type: "text/plain",
        actor: @actor
      )

    assert %{success: 1, failure: 0} =
             Oban.drain_queue(
               queue: AshOban.Info.oban_trigger(Blob, :run_pending_analyzers).queue
             )

    {Ash.get!(host, post.id, authorize?: false), Ash.get!(Blob, blob.id)}
  end

  test "a job without an actor writes to a host whose policies have the bypass" do
    {post, blob} = run_job!(GuardedPost)

    assert post.line_count == 3
    assert blob.analyzers[@analyzer]["status"] == "complete"
    refute Map.has_key?(blob.analyzers[@analyzer], "write_error")
  end

  test "without the bypass, the refused write is recorded on the entry" do
    {post, blob} = ExUnit.CaptureLog.with_log(fn -> run_job!(LockedPost) end) |> elem(0)

    assert is_nil(post.line_count)
    assert blob.analyzers[@analyzer]["status"] == "complete"
    assert blob.analyzers[@analyzer]["write_error"] =~ "forbidden"
    refute blob.analyzers[@analyzer]["write_error"] =~ "Bread Crumbs"
    assert blob.metadata["line_count"] == 3
  end

  # Pins current behaviour, not a promise: a write that fails inside the host
  # update's transaction aborts the job's transaction, so the analyzer's
  # outcome is rolled back with it and nothing is recorded
  test "a write refused inside the host update's transaction fails the job" do
    post = Ash.create!(HookedPost, %{title: "hooked"})

    {:ok, %{blob: blob}} =
      Operations.attach(post, :report, "one\ntwo", filename: "r.txt", content_type: "text/plain")

    queue = AshOban.Info.oban_trigger(Blob, :run_pending_analyzers).queue

    assert %{success: 0, discard: 1} =
             ExUnit.CaptureLog.with_log(fn -> Oban.drain_queue(queue: queue) end) |> elem(0)

    blob = Ash.get!(Blob, blob.id)
    assert blob.pending_analyzers
    assert blob.analyzers[@analyzer]["status"] == "pending"
    refute Map.has_key?(blob.analyzers[@analyzer], "write_error")
    assert is_nil(Ash.get!(HookedPost, post.id).line_count)
  end

  # Attaches in `tenant`, runs the analyzer job, and returns the post as
  # stored, read in `host_tenant`, and the attached blob
  defp run_tenant_job!(tenant, host_tenant) do
    post = Ash.create!(TenantPost, %{title: "tenant"}, tenant: tenant)

    {:ok, %{blob: blob}} =
      Operations.attach(post, :report, "one\ntwo",
        filename: "r.txt",
        content_type: "text/plain",
        tenant: tenant
      )

    queue = AshOban.Info.oban_trigger(TenantBlob, :run_pending_analyzers).queue
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: queue)

    {Ash.get!(TenantPost, post.id, tenant: host_tenant, authorize?: false), blob}
  end

  test "a struct tenant reaches the host record through the job" do
    tenant = %AshStorage.Test.Tenant{id: Ash.UUID.generate()}

    assert {%{line_count: 2}, _blob} = run_tenant_job!(tenant, tenant)
  end

  test "the host is written in its tenant when the job's tenant differs" do
    tenant = %AshStorage.Test.SplitTenant{id: Ash.UUID.generate()}

    {post, blob} = run_tenant_job!(tenant, tenant)

    # the job ran in the blob's tenant, the host was written in the host's
    assert blob.org_id == "storage-" <> tenant.id
    assert post.org_id == tenant.id
    assert post.line_count == 2
  end

  describe "two analyzers completing on one blob" do
    setup do
      post = Ash.create!(GuardedPost, %{title: "two"}, actor: @actor)

      {:ok, %{blob: blob}} =
        Operations.attach(post, :report, "one two",
          filename: "r.txt",
          content_type: "text/plain",
          actor: @actor
        )

      pending = %{"status" => "pending", "opts" => %{}}

      blob =
        Ash.update!(
          blob,
          %{analyzers: %{"a" => pending, "b" => pending}, pending_analyzers: true},
          action: :update_metadata
        )

      %{blob: blob}
    end

    # Each update starts from the same stale record, so only the atomic
    # expression keeps the other analyzer's entry
    defp complete!(stale, key, write_error) do
      Ash.update!(
        stale,
        %{analyzer_key: key, status: "complete", metadata_to_merge: %{key => 1}}
        |> then(&if(write_error, do: Map.put(&1, :write_error, write_error), else: &1)),
        action: :complete_analysis
      )
    end

    test "keep each other's entries, one of them with a write error", %{blob: stale} do
      complete!(stale, "a", "the host refused the write")
      complete!(stale, "b", nil)

      blob = Ash.get!(Blob, stale.id)
      assert blob.analyzers["a"]["status"] == "complete"
      assert blob.analyzers["a"]["write_error"] == "the host refused the write"
      assert blob.analyzers["b"]["status"] == "complete"
      refute Map.has_key?(blob.analyzers["b"], "write_error")
      assert blob.metadata == %{"a" => 1, "b" => 1}
      refute blob.pending_analyzers
    end

    test "a later success removes only its write error", %{blob: stale} do
      complete!(stale, "a", "first")
      complete!(stale, "b", "second")
      complete!(stale, "a", nil)

      blob = Ash.get!(Blob, stale.id)
      refute Map.has_key?(blob.analyzers["a"], "write_error")
      assert blob.analyzers["b"]["write_error"] == "second"
    end
  end
end
