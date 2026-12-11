defmodule AshStorage.Test.PgBlob do
  @moduledoc false
  use Ash.Resource,
    domain: AshStorage.Test.PgDomain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage.BlobResource, AshOban]

  postgres do
    table "storage_blobs"
    repo(AshStorage.TestRepo)
  end

  blob do
    signing_secret "ash-storage-test-signing-secret-0123456789"
  end

  services do
    service :test, {AshStorage.Service.Test, []}
    service :refusing, {AshStorage.Test.RefusingUploadService, []}
    service :failing_delete, {AshStorage.Test.FailingDeleteService, []}
    # a Mirror with no children, which raises when it is called
    service :raising, {AshStorage.Service.Mirror, []}
  end

  oban do
    triggers do
      trigger :purge_blob do
        action :purge_blob
        read_action :read_blobs
        where expr(state == :purging)
        scheduler_cron("* * * * *")
        max_attempts(3)
        scheduler_module_name(AshStorage.Test.PgBlob.PurgeBlobScheduler)
        worker_module_name(AshStorage.Test.PgBlob.PurgeBlobWorker)
      end

      trigger :generate_variant do
        action :generate_variant
        read_action :read_blobs
        where expr(variant_due)
        scheduler_cron("* * * * *")
        max_attempts(3)
        scheduler_module_name(AshStorage.Test.PgBlob.GenerateVariantScheduler)
        worker_module_name(AshStorage.Test.PgBlob.GenerateVariantWorker)
      end

      trigger :run_pending_analyzers do
        action :run_pending_analyzers
        read_action :read_blobs
        where expr(pending_analyzers == true)
        scheduler_cron("* * * * *")
        max_attempts(3)
        scheduler_module_name(AshStorage.Test.PgBlob.RunPendingAnalyzersScheduler)
        worker_module_name(AshStorage.Test.PgBlob.RunPendingAnalyzersWorker)
      end

      trigger :sweep_blob do
        action :sweep_blob
        read_action :read_blobs
        where expr(sweepable)
        scheduler_cron("0 * * * *")
        max_attempts(3)
        scheduler_module_name(AshStorage.Test.PgBlob.SweepBlobScheduler)
        worker_module_name(AshStorage.Test.PgBlob.SweepBlobWorker)
      end
    end
  end

  attributes do
    uuid_primary_key :id
  end
end
