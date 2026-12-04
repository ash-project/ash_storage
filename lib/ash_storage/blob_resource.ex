defmodule AshStorage.BlobResource do
  @moduledoc """
  A Spark extension for configuring a blob resource.

  Apply this extension to a resource that will store blob (file) metadata.
  The transformer will add the required attributes and actions.

  ## Usage

      defmodule MyApp.Storage.Blob do
        use Ash.Resource,
          domain: MyApp.Storage,
          data_layer: AshPostgres.DataLayer,
          extensions: [AshStorage.BlobResource]

        postgres do
          table "storage_blobs"
          repo MyApp.Repo
        end
      end

  The resource needs exactly one primary key attribute, of any name and type;
  every reference to a blob (`variant_of_blob_id`, an attachment's `blob_id`,
  the `blob_id` argument of `detach_<name>` and `purge_<name>`) takes its type.

  The following attributes are added automatically.

  Public and writable, so an action of yours may change them:
  - `filename` (string, required)
  - `metadata` (map, default `%{}`) - the caller's metadata and what analyzers found

  Public, not writable:
  - `content_type` (string)
  - `byte_size` (integer) - file size in bytes (nil for pending direct uploads)

  Private and not writable, the library's bookkeeping. They are on the records
  your code loads, but not in API layers, filters from outside, or the input
  of any action:
  - `key` (string, required) - unique storage key
  - `checksum` (string) - the algorithm and the base64 digest, as
    `"md5:<base64>"`; a value without a tag, written before the tag, is an
    MD5 (nil when unknown)
  - `service_name` (atom, required)
  - `service_opts` (map, default `%{}`) - persisted service options for async operations
  - `analyzers` (map, default `%{}`) - each analyzer's status
  - `state` (atom, default `:stored`) - `:pending` from
    `AshStorage.Operations.prepare_direct_upload/3` until an attach confirms
    the upload, `:stored` once the file is in the service, `:purging` once a
    purge job is to remove the blob
  - `pending_analyzers`, `pending_variants` (booleans, default `false`) - work
    a background job still has to do
  - `inserted_at`, `updated_at` - timestamps, unless the resource declares
    attributes of those names
  - `variant_of_blob_id`, `variant_name`, `variant_digest` - set on a variant's
    blob

  To show one of the private values through an API, add a calculation, for
  example `calculate :analysis, :map, expr(analyzers)`.

  Two identities are added: `:unique_key` on `service_name` and `key`, and
  `:unique_variant` on `variant_of_blob_id`, `variant_name` and
  `variant_digest`. Under multitenancy both are per tenant. On a data layer
  without unique indexes (ETS, Mnesia), Ash checks them in a `before_action`
  hook through the primary read, so a primary read that hides rows hides them
  from the check, and an update action you declare on the resource needs
  `require_atomic? false`.

  The following actions are added. AshStorage calls them itself; call
  `AshStorage.Operations` and the host's actions instead. They accept no
  input: the library sets the attributes itself. A resource that declares an
  action under one of these names does not compile.

  - `:create_blob` (create)
  - `:read_blobs` (read) - with optional keyset pagination; the read
    action the AshOban triggers below should name
  - `:destroy_blob` (destroy)
  - `:update_blob` (update)
  - `:mark_for_purge` (update) - moves the blob to `:purging`
  - `:complete_analysis` (update) - records one analyzer's outcome:
    its `status`, the metadata it found (`metadata_to_merge`), when it failed,
    the reason as text (`error`), and when writing its `write_attributes` to the
    host record failed, that reason as text (`write_error`)
  - `:create_variant` (create)
  - `:run_pending_analyzers` (update) - runs the `analyze: :oban`
    analyzers
  - `:run_pending_variants` (update) - generates the
    `generate: :oban` variants
  - `:purge_blob` (destroy) - destroys the blob's variants and then the
    record, and deletes their files from storage

  None of them is primary. When the resource declares no primary read, a
  primary `:read` with the pagination of `defaults [:read]` is added, so that
  `Ash.read/2` and `Ash.get/3` work; a primary read you declare, or
  `defaults [:read]`, replaces it. A non-primary read named `:read` on a
  resource without a primary read does not compile. Declare create, update and
  destroy actions as you need them.

  For policies on a blob resource, see
  [Authorization and multitenancy](authorization.md).

  ## AshOban integration

  To enable async file purging, add `AshOban` to your blob resource's extensions
  and define a trigger named `:purge_blob` that runs the `:purge_blob` action:

      defmodule MyApp.Storage.Blob do
        use Ash.Resource,
          extensions: [AshStorage.BlobResource, AshOban]

        oban do
          triggers do
            trigger :purge_blob do
              action :purge_blob
              read_action :read_blobs
              where expr(state == :purging)
              scheduler_cron "* * * * *"
              max_attempts 3
            end
          end
        end
      end

  AshStorage enqueues its jobs on the triggers named `:purge_blob`,
  `:run_pending_analyzers` and `:run_pending_variants`, and each must run the
  action of its name: a trigger with one of these names that runs another
  action does not compile. A trigger's `where` picks the blobs its job is for:
  `state == :purging` for `:purge_blob`, `pending_analyzers == true` for
  `:run_pending_analyzers` and `pending_variants == true` for
  `:run_pending_variants`. The `:purge_blob` action purges any blob it is given,
  so the `where` of the `:purge_blob` trigger is required: without it the
  trigger's scheduler would purge every blob, and the resource does not
  compile. Other triggers on these actions, under other names, are the
  application's: AshStorage does not enqueue on them.

  `read_action :read_blobs` is optional: without it a trigger reads through
  the primary read, which works for the fallback `:read` and for
  `defaults [:read]`, but fails to compile once you declare a primary read
  without keyset pagination, and skips the blobs that read filters out. A
  `read_action` that names no read action of the resource does not compile.

  With the `:purge_blob` trigger, dependent attachment purging on record
  destroy moves blobs to `state: :purging` instead of deleting files
  synchronously. The trigger then picks them up and runs `:purge_blob`, which
  removes the blob's variants first and then the blob, with their files.
  """

  @blob %Spark.Dsl.Section{
    name: :blob,
    describe: "Configuration for the blob resource.",
    schema: []
  }

  use Spark.Dsl.Extension,
    sections: [@blob],
    transformers: [AshStorage.BlobResource.Transformers.SetupBlob]
end
