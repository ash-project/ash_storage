defmodule Demo.Blob do
  @moduledoc false
  use Ash.Resource,
    domain: Demo.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage.BlobResource, AshOban],
    notifiers: [Demo.BlobNotifier]

  postgres do
    table "storage_blobs"
    repo(Demo.Repo)
  end

  blob do
    signing_secret "dev-signing-secret-for-blob-urls!"
    base_url "/blobs"
  end

  services do
    service :s3,
            {AshStorage.Service.S3,
             bucket: "ash-storage-dev",
             region: "us-east-1",
             access_key_id_env: "ASH_STORAGE_DEV_S3_ACCESS_KEY_ID",
             secret_access_key_env: "ASH_STORAGE_DEV_S3_SECRET_ACCESS_KEY",
             endpoint_url: "http://localhost:19000",
             presigned: true}

    service :disk,
            {AshStorage.Service.Disk,
             root: "tmp/dev_storage",
             base_url: "/disk_files",
             url_secret: "dev-secret-key-for-signed-urls!!"}
  end

  oban do
    triggers do
      trigger :purge_blob do
        action :purge_blob
        read_action :read_blobs
        where expr(state == :purging)
        scheduler_cron("* * * * *")
        max_attempts(3)
        scheduler_module_name(Demo.Blob.PurgeBlobScheduler)
        worker_module_name(Demo.Blob.PurgeBlobWorker)
      end

      trigger :generate_variant do
        action :generate_variant
        read_action :read_blobs
        where expr(variant_due)
        scheduler_cron("* * * * *")
        max_attempts(3)
        scheduler_module_name(Demo.Blob.GenerateVariantScheduler)
        worker_module_name(Demo.Blob.GenerateVariantWorker)
      end

      trigger :run_pending_analyzers do
        action :run_pending_analyzers
        read_action :read_blobs
        where expr(pending_analyzers == true)
        scheduler_cron("* * * * *")
        max_attempts(3)
        scheduler_module_name(Demo.Blob.RunPendingAnalyzersScheduler)
        worker_module_name(Demo.Blob.RunPendingAnalyzersWorker)
      end
    end
  end

  attributes do
    uuid_primary_key :id
  end
end
