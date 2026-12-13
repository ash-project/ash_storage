defmodule AshStorage.Operations do
  @moduledoc """
  Core operations for managing file attachments.

  These functions are convenience wrappers around Ash actions that are
  automatically added to the parent resource by the `AshStorage` extension.
  Each function calls the corresponding action on the parent resource.

  The underlying actions are:

  - `:attach_<name>` — upload file, create blob + attachment, run analyzers
  - `:detach_<name>` — remove attachment record(s) without deleting files
  - `:purge_<name>` — remove attachment + blob records and delete files

  `purge_marked/2` and `sweep/2` clean up what those actions leave; see
  [Purging and cleanup](purging-and-cleanup.md).
  """

  require Ash.Query

  alias AshStorage.Pipeline
  alias AshStorage.Pipeline.{Scope, SignedId}
  alias AshStorage.Service.Context

  @doc """
  Attach a file to a record.

  Calls the `:attach_<name>` action on the parent resource, which uploads the
  file, creates a blob record, creates an attachment record, and runs analyzers.

  For `has_one_attached`, any existing attachment is replaced.
  For `has_many_attached`, the new attachment is appended.

  It runs the `attach_<name>` update action, with everything that action
  carries: its policies, changes, validations and notifications. To attach as part of another action, call it from that action's
  `after_action` hook; the "Migrating to 1.0" guide shows how. To
  attach within the action itself, use `AshStorage.Changes.Builtins.attach_file/2`.

  ## Options

  - `:filename` - (required) the original filename
  - `:content_type` - MIME type (default: `"application/octet-stream"`)
  - `:metadata` - additional metadata map
  - `:actor` - the actor performing the operation
  - `:tenant` - the tenant
  - `:authorize?` - whether to run authorization
  - `:context` - context for the actions the call runs
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's
  """
  def attach(record, attachment_name, io, opts \\ []) do
    {arg_opts, action_opts} = Keyword.split(opts, [:filename, :content_type, :metadata])

    args = %{
      io: io,
      filename: Keyword.fetch!(arg_opts, :filename),
      content_type: Keyword.get(arg_opts, :content_type, "application/octet-stream"),
      metadata: Keyword.get(arg_opts, :metadata, %{})
    }

    action_opts =
      Keyword.put(action_opts, :action, String.to_existing_atom("attach_#{attachment_name}"))

    case Ash.update(record, args, action_opts) do
      {:ok, record} ->
        {:ok,
         %{
           blob: metadata(record, attachment_name, "blob"),
           attachment: metadata(record, attachment_name, "attachment"),
           record: record
         }}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Prepare a direct upload: create a blob record and return a signed upload
  target and a signed blob id, as an `AshStorage.DirectUpload`.

  The upload target is service-specific, such as an S3 presigned URL/form or an
  Azure Blob SAS URL. This stays as a standalone function since no parent record
  is involved yet.

  `:signed_blob_id` is the id the client sends to the host's action that
  attaches it with `AshStorage.Changes.Builtins.attach_blob/2` once the file
  is uploaded. It is signed for `resource` and `attachment_name` as
  `sign_blob_id/4` signs one, and needs the blob resource's
  `signing_secret`. The result does not hold the blob. An `:expires_in`
  longer than the blob
  resource's grace period is refused with
  `{:error, {:expires_in_exceeds_grace_period, max_seconds}}`, and
  `bind_actor?: true` without an actor that has an identity with
  `{:error, :actor_not_bindable}`; in both cases no blob is created.

  A service that does not grant `:direct_upload`, such as
  `AshStorage.Service.Disk`, gives
  `{:error, %AshStorage.Error.Unsupported{capability: :direct_upload}}`, and
  no blob is created.

  The blob's key follows the attachment's `path`, called with a `nil` changeset.
  When the key breaks the rules in `AshStorage.Key`, the result is
  `{:error, {:invalid_storage_key, reason, key}}` and no blob is created. When
  the service refuses to sign the upload, its error is returned and the blob
  row is removed again.

  There is no host record and no host action to authorize the upload, so the
  blob is created as one of the library's own calls, which
  `AshStorage.Checks.AshStorageInteraction` matches. Authorize the caller
  before you call this function.

  ## Options

  - `:filename` - (required) the original filename
  - `:content_type` - MIME type (default: `"application/octet-stream"`)
  - `:byte_size` - expected file size in bytes (default: `0`)
  - `:checksum` - the checksum the client declares: a base64 MD5, bare as
    before or as `"md5:<base64>"` (default: none). A `"sha256:<base64>"` is
    refused with `{:error, :checksum_unverifiable}` and no blob is created:
    the attach confirms the upload against the MD5 the service reports.
  - `:metadata` - additional metadata map
  - `:expires_in` - seconds the signed blob id is valid, a positive integer
    (default: a day, or the blob resource's grace period when that is shorter)
  - `:bind_actor?` - bind the signed blob id to the actor, which the attach
    must then have: a record of an Ash resource whose primary key has no
    `nil` or empty part, a non-empty string or an integer (default: `false`)
  - `:actor` - the actor performing the operation
  - `:tenant` - the tenant
  - `:authorize?` - whether to run authorization
  - `:context` - context for the actions the call runs
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's
  """
  @spec prepare_direct_upload(Ash.Resource.t(), atom(), keyword()) ::
          {:ok, AshStorage.DirectUpload.t()} | {:error, term()} | :error
  def prepare_direct_upload(resource, attachment_name, opts \\ []) do
    {sign_opts, opts} = Keyword.split(opts, [:expires_in, :bind_actor?])
    scope = Scope.from_opts(opts)

    with {:ok, target} <- resolve_for_direct_upload(resource, attachment_name),
         {:ok, {service_mod, ctx}} <- AshStorage.Pipeline.Service.for_target(target, scope),
         :ok <-
           AshStorage.Pipeline.Service.check_grant(
             service_mod,
             ctx,
             :direct_upload,
             :direct_upload
           ),
         # Everything that refuses the id is checked before the row exists
         {:ok, plan} <- SignedId.check(target, scope, sign_opts) do
      arg_opts = Keyword.take(opts, [:filename, :content_type, :byte_size, :checksum, :metadata])

      filename = Keyword.fetch!(arg_opts, :filename)
      content_type = Keyword.get(arg_opts, :content_type, "application/octet-stream")
      byte_size = Keyword.get(arg_opts, :byte_size, 0)
      checksum = Keyword.get(arg_opts, :checksum)
      metadata = Keyword.get(arg_opts, :metadata, %{})

      with :ok <- confirmable_checksum(checksum),
           {:ok, key} <- AshStorage.resolve_key(target.attachment, ctx, nil),
           {:ok, blob} <-
             AshStorage.Pipeline.Rows.create_blob(
               target.blob_resource,
               %{
                 key: key,
                 filename: filename,
                 content_type: content_type,
                 byte_size: byte_size,
                 checksum: checksum,
                 service_name: AshStorage.Pipeline.Service.stored_name(target.service),
                 metadata: metadata
               },
               # until an attach confirms the upload
               :pending,
               # No host action authorizes this, so the blob is created as one
               # of the library's calls; the caller authorizes beforehand
               Scope.to_opts(scope)
             ) do
        case service_mod.direct_upload(key, ctx) do
          {:ok, upload_info} ->
            {:ok, signed_id, expires_at} = SignedId.sign(blob, target, scope, plan)
            {:ok, AshStorage.DirectUpload.new(upload_info, signed_id, expires_at)}

          # nothing will be uploaded for the row
          {:error, _} = error ->
            AshStorage.Pipeline.Rows.destroy_pending(blob, Scope.to_opts(scope))
            error
        end
      end
    end
  end

  @doc """
  Sign an id for `blob`, for the attachment `attachment_name` of `resource`.

  A signed blob id is an `AshStorage.Token` of the purpose `attach_blob`,
  signed with the blob resource's `signing_secret`. It names the blob, the
  host resource, the attachment and the tenant of the call, and with
  `bind_actor?: true` the actor of the call. It expires. Its claims are
  readable by whoever holds it: the blob's key is in it, in clear.

  The id names a kind of record, not a record, and can be used more than
  once while it is valid. The function authorizes nobody: the code that
  calls it decides who gets the id.

  An id never outlives the blob resource's `grace_period`, counted from the
  blob's `updated_at`, so that `sweep/2` keeps the blob while the id is
  valid. For a blob that no attachment row references and whose grace period
  would end first, the call stamps the blob's `updated_at`, as a detach does.
  A blob that a row references is stamped by the detach that lets go of it.

  Returns `{:ok, signed_id}`, or `{:error, reason}` with:

  - `{:unknown_attachment, name}` - `resource` has no such attachment
  - `:blob_not_attachable` - the blob is a variant or marked for purge
  - `{:expires_in_exceeds_grace_period, max_seconds}` - `:expires_in` is
    longer than the grace period
  - `:actor_not_bindable` - `bind_actor?: true` without an actor that has an
    identity: a record of an Ash resource whose primary key has no `nil` or
    empty part, a non-empty string or an integer

  Raises `ArgumentError` when the blob resource has no `signing_secret`, when
  `blob` is not a blob of `resource`'s blob resource, or when an option is
  invalid.

  ## Options

  - `:expires_in` - seconds the id is valid, a positive integer (default: a
    day, or the grace period when that is shorter)
  - `:bind_actor?` - bind the id to the actor, which the attach must then
    have: a record of an Ash resource whose primary key has no `nil` or empty
    part, a non-empty string or an integer (default: `false`)
  - `:actor` - the actor performing the operation
  - `:tenant` - the tenant
  - `:authorize?` - whether to run authorization
  - `:context` - context for the actions the call runs
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's
  """
  @spec sign_blob_id(struct(), Ash.Resource.t(), atom(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def sign_blob_id(blob, resource, attachment_name, opts \\ []) do
    {sign_opts, opts} = Keyword.split(opts, [:expires_in, :bind_actor?])

    with {:ok, target} <- Pipeline.resolve(resource, attachment_name),
         {:ok, signed_id, _expires_at} <-
           SignedId.issue(blob, target, Scope.from_opts(opts), sign_opts) do
      {:ok, signed_id}
    end
  end

  # The attach confirms a direct upload against the MD5 the service reports,
  # so a declared SHA-256 could only fail there, after the client uploaded
  defp confirmable_checksum(checksum) do
    case AshStorage.Checksum.parse(checksum) do
      {:ok, {:sha256, _}} -> {:error, :checksum_unverifiable}
      _ -> :ok
    end
  end

  # This function has always answered a bare `:error` for an unknown attachment
  defp resolve_for_direct_upload(resource, attachment_name) do
    case Pipeline.resolve(resource, attachment_name) do
      {:ok, target} -> {:ok, target}
      {:error, {:unknown_attachment, _}} -> :error
    end
  end

  @doc """
  Detach an attachment from a record without deleting the blob or file.

  Calls the `:detach_<name>` action on the parent resource. The blob and its
  file are kept, and the blob's `updated_at` is stamped: `sweep/2` purges the
  blob once the blob resource's grace period has passed, unless an attachment
  row references it again by then.

  ## Options

  - `:blob_id` - (required for `has_many_attached`) which attachment to
    detach: the key of its blob, of the type of the blob resource's primary
    key, whatever that attribute is named. A value that does not cast to that
    type is refused.
  - `:actor` - the actor performing the operation
  - `:tenant` - the tenant
  - `:authorize?` - whether to run authorization
  - `:context` - context for the actions the call runs
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's
  """
  def detach(record, attachment_name, opts \\ []) do
    {arg_opts, action_opts} = Keyword.split(opts, [:blob_id])

    args = %{blob_id: Keyword.get(arg_opts, :blob_id)}

    action_opts =
      Keyword.put(action_opts, :action, String.to_existing_atom("detach_#{attachment_name}"))

    case Ash.update(record, args, action_opts) do
      {:ok, record} ->
        {:ok, metadata(record, attachment_name, "detached") || []}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Detach all attachments for a given name from a record.

  Calls the `:detach_<name>` action with `all: true`. The blobs are kept as
  `detach/3` keeps them.

  ## Options

  - `:actor` - the actor performing the operation
  - `:tenant` - the tenant
  - `:authorize?` - whether to run authorization
  - `:context` - context for the actions the call runs
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's
  """
  def detach_all(record, attachment_name, opts \\ []) do
    args = %{all: true}

    action_opts =
      Keyword.put(opts, :action, String.to_existing_atom("detach_#{attachment_name}"))

    case Ash.update(record, args, action_opts) do
      {:ok, record} ->
        {:ok, metadata(record, attachment_name, "detached") || []}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Purge an attachment: destroy the attachment record, blob record, and file.

  Calls the `:purge_<name>` action on the parent resource.

  ## Options

  - `:blob_id` - (required for `has_many_attached` unless `:all` is true)
    which attachment to purge: the key of its blob, of the type of the blob
    resource's primary key, whatever that attribute is named. A value that
    does not cast to that type is refused.
  - `:all` - purge all attachments for this name (default: `false`)
  - `:actor` - the actor performing the operation
  - `:tenant` - the tenant
  - `:authorize?` - whether to run authorization
  - `:context` - context for the actions the call runs
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's
  """
  def purge(record, attachment_name, opts \\ []) do
    {arg_opts, action_opts} = Keyword.split(opts, [:blob_id, :all])

    args = %{
      blob_id: Keyword.get(arg_opts, :blob_id),
      all: Keyword.get(arg_opts, :all, false)
    }

    action_opts =
      Keyword.put(action_opts, :action, String.to_existing_atom("purge_#{attachment_name}"))

    case Ash.update(record, args, action_opts) do
      {:ok, record} ->
        {:ok, metadata(record, attachment_name, "purged") || []}

      {:error, error} ->
        {:error, error}
    end
  end

  # What a host action put in the record's metadata under the attachment's
  # name. The action has run, so its change has made the key.
  defp metadata(record, attachment_name, suffix) do
    record.__metadata__[String.to_existing_atom("#{attachment_name}_#{suffix}")]
  end

  @doc """
  Purge the blobs of `blob_resource` that are marked for purge (`:purging`),
  their variants and their files, through the blob resource's `:purge_blob`
  action, one blob at a time and in the order of their primary keys.

  Blobs are marked when their last attachment is removed. With an AshOban
  trigger named `:purge_blob` its jobs purge them; this function is for
  blobs no job took care of, such as blobs marked inside a transaction the
  caller opened, or whose jobs ran out of attempts. Call it from your
  scheduler.

  Returns `{:ok, %{purged: n, restored: n, errors: [{blob_id, reason}]}}`.
  A blob still referenced by an attachment row is not purged but put back
  to `:stored` and counted in `restored`. A blob that could not be purged,
  for example because its file could not be deleted, stays `:purging`, is
  logged, and is listed in `errors`; a later call tries it again.

  ## Options

  - `:limit` - how many blobs to purge in this call (default: 1000)
  - `:actor` - the actor performing the operation
  - `:tenant` - the tenant
  - `:authorize?` - whether to run authorization
  - `:context` - context for the actions the call runs
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's
  """
  @spec purge_marked(Ash.Resource.t(), keyword()) ::
          {:ok,
           %{
             purged: non_neg_integer(),
             restored: non_neg_integer(),
             errors: [{term(), term()}]
           }}
          | {:error, term()}
  def purge_marked(blob_resource, opts \\ []) do
    {limit, opts} = Keyword.pop(opts, :limit, 1_000)
    scope = Scope.from_opts(opts)
    key = AshStorage.Pipeline.BlobKey.name(blob_resource)

    blob_resource
    |> Ash.Query.filter(state == :purging)
    |> Ash.Query.sort([{key, :asc}])
    |> Ash.Query.limit(limit)
    |> Ash.read(Scope.to_opts(scope, action: :read_blobs))
    |> case do
      {:ok, blobs} -> {:ok, AshStorage.Pipeline.Purge.execute(blobs, scope)}
      {:error, _} = error -> error
    end
  end

  @doc """
  Sweep the blobs of `blob_resource` that no attachment row references once
  their grace period has passed, with their variants and their files.

  A blob qualifies when it is a source blob (not a variant), is not marked
  for purge, no row of any attachment resource of `blob_resource`
  references it, and its `updated_at` is older than the blob resource's
  `grace_period` (48 hours unless the `blob` section sets another). A
  detach stamps `updated_at`, so a detached blob is kept for the whole grace
  period; a direct upload that was prepared and never attached counts from
  when it was prepared.

  The call first purges the blobs already marked, as `purge_marked/2` does.
  Then it reads up to `:limit` qualifying blobs, oldest first, and runs the
  blob resource's `:sweep_blob` action on each, which checks the blob again
  under the lock on its row and marks it for purge. With an AshOban trigger
  named `:purge_blob` the marked blobs are left to its jobs; without it
  they are purged in this call.

  Returns `{:ok, counts}` with:

  - `:purging` - blobs found marked for purge
  - `:unattached` - blobs found that qualify
  - `:marked` - blobs this call marked for purge
  - `:purged` - blobs this call removed
  - `:restored` - blobs this call found marked while an attachment row
    references them, and put back to `:stored`
  - `:errors` - `{blob_id, reason}` for each blob that could not be marked
    or purged; a failed purge is also logged. A later call tries both again

  With `dry_run?: true` only `:purging` and `:unattached` are counted, and
  nothing is changed.

  One call sweeps one tenant, the one in its options. A blob resource whose
  multitenancy differs from one of its attachment resources' is refused with
  an error. `mix ash_storage.sweep` runs it from a shell; see
  [Purging and cleanup](purging-and-cleanup.md).

  ## Options

  - `:limit` - how many blobs each of the two passes takes (default: 1000)
  - `:dry_run?` - count without changing anything (default: `false`)
  - `:actor` - the actor performing the operation
  - `:tenant` - the tenant
  - `:authorize?` - whether to run authorization
  - `:context` - context for the actions the call runs
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's
  """
  @spec sweep(Ash.Resource.t(), keyword()) ::
          {:ok,
           %{
             purging: non_neg_integer(),
             unattached: non_neg_integer(),
             marked: non_neg_integer(),
             purged: non_neg_integer(),
             restored: non_neg_integer(),
             errors: [{term(), term()}]
           }}
          | {:error, term()}
  def sweep(blob_resource, opts \\ []), do: AshStorage.Pipeline.Sweep.run(blob_resource, opts)

  @doc """
  Delete a file from a storage service.
  """
  def delete_from_service(service_mod, %Context{} = ctx, key) do
    service_mod.delete(key, ctx)
  end

  @doc """
  Download a blob's bytes from its storage service, verifying them against
  `blob.checksum` when one is recorded: an MD5 by the service, a SHA-256
  after the download. A checksum that cannot be read fails the download with
  `{:error, {:invalid_checksum, reason, value}}`.

  Internal callers (analyzers, variant generation) should use this instead of
  calling `Service.download/2` directly so verification stays consistent.
  External callers that don't want the integrity check can keep calling the
  service callback themselves.

  ## Options
  - `:actor` - the current actor
  - `:tenant` - the current tenant
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's
  """
  def download(blob, opts \\ []) do
    with {:ok, service} <- AshStorage.Pipeline.Service.for_blob(blob, Scope.from_opts(opts)) do
      AshStorage.Checksum.download(blob, service)
    end
  end

  @doc """
  Stream a blob's bytes from its storage service.

  Returns `{:ok, enumerable}` where the enumerable yields binary chunks that
  concatenate to the stored bytes. Services implementing the optional
  `c:AshStorage.Service.stream_download/2` callback stream lazily; the rest fall
  back to `download/2` and yield the whole body as a single in-memory chunk —
  switching to `stream_download/2` only bounds memory use for services that
  actually implement the callback (`AshStorage.Service.Disk`, and
  `AshStorage.Service.Mirror` when the child it reads from does).

  Unlike `download/2`, no checksum verification happens on either path — the
  bytes are handed to the caller before the full body is known. Use
  `download/2` when the blob's `:checksum` must be verified.

  Enumerating the result can still fail after `{:ok, _}` is returned (e.g. the
  underlying file is removed between the existence check and the first read).
  Callers that have already started sending a response to a client should be
  prepared to handle that.

  ## Options
  - `:actor` - the current actor
  - `:tenant` - the current tenant
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's
  """
  def stream_download(blob, opts \\ []) do
    with {:ok, {service_mod, ctx}} <-
           AshStorage.Pipeline.Service.for_blob(blob, Scope.from_opts(opts)) do
      stream_download_from_service(service_mod, ctx, blob.key)
    end
  end

  @doc """
  Stream a file from a storage service, falling back to `download/2` for
  services that don't implement `c:AshStorage.Service.stream_download/2`.

  Callers holding a service module and key rather than a blob record (a proxy
  plug, for instance) should go through this function so unimplemented services
  keep working. No checksum verification happens on either path, regardless of
  whether the context carries an `:expected_md5`.
  """
  def stream_download_from_service(service_mod, %Context{} = ctx, key) do
    ctx = Context.put_expected_md5(ctx, nil)

    if Code.ensure_loaded?(service_mod) and function_exported?(service_mod, :stream_download, 2) do
      service_mod.stream_download(key, ctx)
    else
      with {:ok, data} <- service_mod.download(key, ctx) do
        {:ok, if(data == "", do: [], else: [data])}
      end
    end
  end

  @doc """
  Run a specific analyzer on a blob, downloading the file from storage if needed.

  `name` is the analyzer's name, as an atom or a string, such as
  `:dimensions`. It runs the analyzer whatever the status of its entry: it
  downloads the blob's file, runs the analyzer with the options its
  declaration has now, and records the outcome through the blob's
  `:complete_analysis` action: the result under the analyzer's name in
  `analysis`, and the analyzer's status. An analyzer that no attachment
  holding the blob declares any more is marked `"stale"` instead. Whether
  the blob has an entry for the analyzer is read from its stored row, not
  from the copy given; without one the result is
  `{:error, :analyzer_not_configured}`.

  ## Options

  - `:actor` - the actor performing the operation
  - `:tenant` - the tenant
  - `:authorize?` - whether to run authorization
  - `:context` - context for the actions the call runs
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's

  Without a tenant, a blob resource with attribute multitenancy runs in the
  tenant of the blob's row.
  """
  def run_analyzer(blob, name, opts \\ []) do
    AshStorage.Pipeline.Analysis.run_pending(blob, name, opts)
  end
end
