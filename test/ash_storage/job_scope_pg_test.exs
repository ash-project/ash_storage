defmodule AshStorage.JobScopePgTest do
  # Background jobs under attribute multitenancy and policies: the jobs get the
  # tenant and the actor of the call that enqueued them.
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

  # Blob rows a caller without an actor may not touch; AshOban's calls are
  # allowed, the library's calls inside a job run as the job's actor
  defmodule Blob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.JobScopePgTest.Domain,
      data_layer: AshPostgres.DataLayer,
      authorizers: [Ash.Policy.Authorizer],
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

    policies do
      bypass AshOban.Checks.AshObanInteraction do
        authorize_if always()
      end

      policy always() do
        authorize_if actor_present()
      end
    end

    oban do
      triggers do
        for {name, condition} <- [
              purge_blob: :pending_purge,
              run_pending_variants: :pending_variants,
              run_pending_analyzers: :pending_analyzers
            ] do
          trigger name do
            action name
            read_action :read
            where expr(^ref(condition) == true)
            actor_persister(AshStorage.Test.ActorPersister)
            scheduler_cron("* * * * *")
            max_attempts(3)
            scheduler_module_name(Module.concat(__MODULE__, Macro.camelize("#{name}_scheduler")))
            worker_module_name(Module.concat(__MODULE__, Macro.camelize("#{name}_worker")))
          end
        end
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :org_id, :string, allow_nil?: false, public?: true
    end
  end

  defmodule Attachment do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.JobScopePgTest.Domain,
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
      blob_resource(AshStorage.JobScopePgTest.Blob)
      belongs_to_resource(:post, AshStorage.JobScopePgTest.Post)
    end

    attributes do
      uuid_primary_key :id
      attribute :org_id, :string, allow_nil?: false, public?: true
    end
  end

  defmodule Post do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.JobScopePgTest.Domain,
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
      blob_resource(AshStorage.JobScopePgTest.Blob)
      attachment_resource(AshStorage.JobScopePgTest.Attachment)

      has_one_attached :report do
        analyzer(AshStorage.Test.TestAnalyzer, analyze: :oban)
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :oban)
      end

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

  @actor %{id: "job-user"}
  @analyzer to_string(AshStorage.Test.TestAnalyzer)

  setup do
    Store.reset!()
    tenant = Ash.UUID.generate()
    %{tenant: tenant, post: Ash.create!(Post, %{title: "jobs"}, tenant: tenant)}
  end

  defp worker(trigger), do: AshOban.Info.oban_trigger(Blob, trigger).worker

  defp drain(trigger) do
    Oban.drain_queue(queue: AshOban.Info.oban_trigger(Blob, trigger).queue)
  end

  defp attach_report!(post, tenant) do
    {:ok, %{blob: blob}} =
      Operations.attach(post, :report, "one\ntwo",
        filename: "r.txt",
        content_type: "text/plain",
        tenant: tenant,
        actor: @actor
      )

    blob
  end

  test "a struct tenant works with background analyzers and variants" do
    tenant = %AshStorage.Test.Tenant{id: Ash.UUID.generate()}
    post = Ash.create!(Post, %{title: "struct"}, tenant: tenant)

    assert {:ok, %{blob: blob}} =
             Operations.attach(post, :report, "one",
               filename: "r.txt",
               content_type: "text/plain",
               tenant: tenant,
               actor: @actor
             )

    assert blob.org_id == tenant.id
    assert blob.analyzers[@analyzer]["tenant"] == tenant.id
  end

  test "the jobs carry the caller's tenant and actor", %{post: post, tenant: tenant} do
    attach_report!(post, tenant)

    for trigger <- [:run_pending_analyzers, :run_pending_variants] do
      assert [job] = all_enqueued(worker: worker(trigger))
      assert job.args["tenant"] == tenant
      assert job.args["actor"] == %{"id" => @actor.id}
    end
  end

  test "the analyzer job completes inside the tenant, as the caller's actor",
       %{post: post, tenant: tenant} do
    blob = attach_report!(post, tenant)

    assert %{success: 1, failure: 0} = drain(:run_pending_analyzers)

    blob = Ash.get!(Blob, blob.id, tenant: tenant, authorize?: false)
    assert blob.analyzers[@analyzer]["status"] == "complete"
    assert blob.metadata["line_count"] == 2
  end

  test "the variant job creates its variant inside the tenant", %{post: post, tenant: tenant} do
    blob = attach_report!(post, tenant)

    assert %{success: 1, failure: 0} = drain(:run_pending_variants)

    assert [variant] = Ash.load!(blob, :variants, tenant: tenant, authorize?: false).variants
    assert variant.org_id == tenant
  end

  test "the purge job of a dependent destroy runs inside the tenant",
       %{post: post, tenant: tenant} do
    {:ok, %{blob: blob}} =
      Operations.attach(post, :cover, "gone", filename: "c.bin", tenant: tenant, actor: @actor)

    Ash.destroy!(post, tenant: tenant, actor: @actor)

    assert [job] = all_enqueued(worker: worker(:purge_blob))
    assert job.args["tenant"] == tenant
    assert job.args["actor"] == %{"id" => @actor.id}

    assert %{success: 1, failure: 0} = drain(:purge_blob)
    assert {:error, _} = Ash.get(Blob, blob.id, tenant: tenant, authorize?: false)
    refute Store.exists?(blob.key)
  end

  test "an entry with a string tenant runs without one being passed",
       %{post: post, tenant: tenant} do
    blob = attach_report!(post, tenant)

    assert {:ok, blob} =
             Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer, actor: @actor)

    assert blob.analyzers[@analyzer]["status"] == "complete"
  end
end
