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

  An attachment the record's resource does not declare is
  `{:error, %AshStorage.Error.NotDeclared{}}`, and no action runs.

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

    with {:ok, name} <- attachment_name(record, attachment_name),
         {:ok, record} <- Ash.update(record, args, action(action_opts, "attach", name)) do
      {:ok,
       %{
         blob: metadata(record, name, "blob"),
         attachment: metadata(record, name, "attachment"),
         record: record
       }}
    end
  end

  # The declared name of an attachment of the record's resource, looked up
  # before the action's name is made from it
  defp attachment_name(%resource{}, attachment_name) do
    with {:ok, target} <- Pipeline.resolve(resource, attachment_name) do
      {:ok, target.attachment.name}
    end
  end

  defp action(opts, prefix, name),
    do: Keyword.put(opts, :action, String.to_existing_atom("#{prefix}_#{name}"))

  @doc """
  Prepare a direct upload: ask the service for an upload target, create a
  blob record, and return the target and a signed blob id, as an
  `AshStorage.DirectUpload`.

  The upload target is service-specific, such as an S3 presigned URL/form or an
  Azure Blob SAS URL. This stays as a standalone function since no parent record
  is involved yet.

  `:signed_blob_id` is the id the client sends to the host's action that
  attaches it with `AshStorage.Changes.Builtins.attach_blob/2` once the file
  is uploaded. It is signed for `resource` and `attachment_name` as
  `sign_blob_id/4` signs one, and needs the blob resource's
  `signing_secret`. The result does not hold the blob.

  The client declares the file before it sends it: its size, which is
  required, its content type, and optionally its checksum. The declared
  size and type are checked against the attachment's `max_size` and
  `content_types` (see the upload rules guide) before the service is
  asked. The service receives an `AshStorage.DirectUpload.Request` with
  every field set, and decides what of it the target holds the client to.

  No blob row is written until the service has returned a target, so a
  refusal, by an option, a rule, the key or the service, leaves no row.
  The row is written `:pending`, with the declared filename, content type,
  size and checksum, and becomes `:stored`, with the size the service
  reports, when an attach confirms the upload; an attach that finds an
  upload that is not what was declared deletes it and leaves the row
  `:pending`. If the row cannot be written, the error is returned and the
  target is not.

  Returns `{:ok, upload}`, or `{:error, reason}` with:

  - `AshStorage.Error.NotDeclared` - `resource` has no such attachment
  - `AshStorage.Error.UnknownService` - the attachment has no service, or
    names one the blob resource cannot resolve
  - an `Ash.Error.Changes.InvalidArgument` on `:byte_size` - no
    `:byte_size`, one that is not a non-negative integer, or one over the
    attachment's `max_size`
  - an `Ash.Error.Changes.InvalidArgument` on `:content_type` - a type the
    attachment's `content_types` does not allow
  - an `Ash.Error.Changes.InvalidArgument` on `:expires_in` - longer than
    the blob resource's grace period
  - an `Ash.Error.Changes.InvalidArgument` on `:upload_expires_in` - longer
    than the signed blob id lives
  - an `Ash.Error.Changes.InvalidArgument` on `:bind_actor?` -
    `bind_actor?: true` without an actor that has an identity
  - `%AshStorage.Error.Unsupported{capability: :direct_upload}` - the
    service does not grant `:direct_upload`, as `AshStorage.Service.Disk`
    without an `:upload_url`
  - `AshStorage.Error.Invalid` with the key and a reason of
    `AshStorage.Key` - the key from the attachment's `path`, called with a
    `nil` changeset, breaks the rules in `AshStorage.Key`, or another file
    has it (`:taken`)
  - `AshStorage.Error.Invalid` with the reason `:malformed_checksum` or
    `:unknown_checksum_algorithm` - a `:checksum` that cannot be read
  - an `Ash.Error.Changes.InvalidArgument` on `:checksum` - a checksum was
    declared, and the target does not verify it in that algorithm
  - the error of the service, when it refuses to sign the upload

  There is no host record and no host action to authorize the upload, so the
  blob is created as one of the library's calls, which
  `AshStorage.Checks.AshStorageInteraction` matches. Authorize the caller
  before you call this function.

  ## Options

  - `:filename` - (required) the original filename
  - `:byte_size` - (required) the size of the file in bytes, a
    non-negative integer. A client that changes the file before it sends
    it declares the size of what it sends.
  - `:content_type` - MIME type (default: `"application/octet-stream"`,
    which is then what the request and the row hold)
  - `:checksum` - the checksum the client declares: a base64 MD5, bare as
    before or as `"md5:<base64>"`, or a `"sha256:<base64>"` (default:
    none). It is accepted when the target names its algorithm in
    `:checksum_algorithm`, that is when the upload will be verified
    against it; otherwise the result is an
    `Ash.Error.Changes.InvalidArgument` on `:checksum`.
  - `:metadata` - additional metadata map
  - `:upload_expires_in` - seconds the target accepts the upload, a
    positive integer, at most the signed blob id's lifetime (default: 900)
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
          {:ok, AshStorage.DirectUpload.t()} | {:error, term()}
  def prepare_direct_upload(resource, attachment_name, opts \\ []) do
    {sign_opts, opts} = Keyword.split(opts, [:expires_in, :bind_actor?])
    scope = Scope.from_opts(opts)

    with {:ok, target} <- Pipeline.resolve(resource, attachment_name),
         {:ok, {service_mod, ctx}} <- AshStorage.Pipeline.Service.for_target(target, scope),
         :ok <-
           AshStorage.Pipeline.Service.check_grant(
             service_mod,
             ctx,
             :direct_upload,
             :direct_upload
           ),
         # Everything that refuses the id is checked before the service is asked
         {:ok, plan} <- SignedId.check(target, scope, sign_opts),
         {:ok, declared} <- declared_upload(opts, plan),
         :ok <- AshStorage.Pipeline.Rules.check(target.attachment, declared),
         {:ok, key} <- AshStorage.resolve_key(target.attachment, ctx, nil, declared.content_type),
         request = upload_request(declared, target),
         {:ok, upload_target} <-
           AshStorage.Pipeline.Service.direct_upload(service_mod, key, ctx, request),
         :ok <- verified_checksum(declared.checksum, upload_target),
         # the row comes last, so that nothing is written for a refused upload
         {:ok, blob} <-
           AshStorage.Pipeline.Rows.create_blob(
             target.blob_resource,
             %{
               key: key,
               filename: declared.filename,
               content_type: declared.content_type,
               byte_size: declared.byte_size,
               checksum: declared.stored_checksum,
               service_name: AshStorage.Pipeline.Service.stored_name(target.service),
               metadata: declared.metadata,
               ash_storage:
                 AshStorage.Pipeline.State.put_upload(
                   %{},
                   upload_closes(upload_target, declared.upload_expires_in)
                 )
             },
             # until an attach confirms the upload
             :pending,
             # No host action authorizes this, so the blob is created as one
             # of the library's calls; the caller authorizes beforehand
             Scope.to_opts(scope)
           ),
         {:ok, signed_id, expires_at} <- SignedId.sign(blob, target, scope, plan) do
      {:ok, AshStorage.DirectUpload.new(upload_target, signed_id, expires_at)}
    else
      {:error, {:upload_rule, rule, _vars} = broken} ->
        field = if rule == :max_size, do: :byte_size, else: :content_type
        {:error, AshStorage.Pipeline.Rules.error(broken, field)}

      other ->
        other
    end
  end

  @default_upload_expires_in 900

  # The options that declare the file, read and checked before anything is
  # asked of the service
  defp declared_upload(opts, plan) do
    with {:ok, byte_size} <- declared_size(Keyword.get(opts, :byte_size)),
         {:ok, checksum} <- AshStorage.Checksum.parse(Keyword.get(opts, :checksum)),
         {:ok, upload_expires_in} <-
           upload_expires_in(Keyword.get(opts, :upload_expires_in), plan.expires_in) do
      {:ok,
       %{
         filename: Keyword.fetch!(opts, :filename),
         content_type: Keyword.get(opts, :content_type) || "application/octet-stream",
         byte_size: byte_size,
         checksum: checksum,
         stored_checksum:
           checksum && AshStorage.Checksum.tag(elem(checksum, 0), elem(checksum, 1)),
         metadata: Keyword.get(opts, :metadata, %{}),
         upload_expires_in: upload_expires_in
       }}
    end
  end

  defp declared_size(byte_size) when is_integer(byte_size) and byte_size >= 0,
    do: {:ok, byte_size}

  defp declared_size(nil) do
    {:error,
     Ash.Error.Changes.InvalidArgument.exception(
       field: :byte_size,
       message: "is required: the size of the file in bytes"
     )}
  end

  defp declared_size(_byte_size) do
    {:error,
     Ash.Error.Changes.InvalidArgument.exception(
       field: :byte_size,
       message: "must be a non-negative integer: the size of the file in bytes"
     )}
  end

  defp upload_expires_in(nil, expires_in),
    do: {:ok, min(@default_upload_expires_in, expires_in)}

  defp upload_expires_in(seconds, expires_in) when is_integer(seconds) and seconds > 0 do
    if seconds <= expires_in,
      do: {:ok, seconds},
      else:
        {:error,
         Ash.Error.Changes.InvalidArgument.exception(
           field: :upload_expires_in,
           message: "must not be longer than the signed blob id lives, `:expires_in`"
         )}
  end

  defp upload_expires_in(other, _expires_in) do
    raise ArgumentError,
          "invalid :upload_expires_in option #{inspect(other)}. Expected a positive integer"
  end

  defp upload_request(declared, target) do
    max_size =
      case AshStorage.Pipeline.Rules.max_size(target.attachment) do
        :infinity -> nil
        bytes -> bytes
      end

    %AshStorage.DirectUpload.Request{
      content_type: declared.content_type,
      filename: declared.filename,
      byte_size: declared.byte_size,
      checksum: declared.checksum,
      expires_in: declared.upload_expires_in,
      max_size: max_size
    }
  end

  # A declared checksum is only accepted where the upload will be verified
  # against it, by the service as it receives the bytes or at confirmation
  defp verified_checksum(nil, _upload_target), do: :ok
  defp verified_checksum({algorithm, _}, %{checksum_algorithm: algorithm}), do: :ok

  defp verified_checksum(_checksum, _upload_target) do
    {:error,
     Ash.Error.Changes.InvalidArgument.exception(
       field: :checksum,
       message: "cannot be verified by the upload's target in its algorithm"
     )}
  end

  # When the upload window closes, in Unix seconds: the target's, else the
  # requested lifetime from now
  defp upload_closes(%{expires_at: %DateTime{} = expires_at}, _seconds),
    do: DateTime.to_unix(expires_at)

  defp upload_closes(_upload_target, seconds), do: System.system_time(:second) + seconds

  @doc """
  Sign an id for `blob`, for the attachment `attachment_name` of `resource`.

  A signed blob id is a token for attaching, signed with the blob
  resource's `signing_secret`. It names the blob, the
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

  - `AshStorage.Error.NotDeclared` - `resource` has no such attachment
  - `AshStorage.Error.Invalid` with the blob's key and the reason
    `:not_attachable` - the blob is a variant or marked for purge
  - an `Ash.Error.Changes.InvalidArgument` on `:expires_in` - longer than
    the grace period
  - an `Ash.Error.Changes.InvalidArgument` on `:bind_actor?` -
    `bind_actor?: true` without an actor that has an identity: a record of
    an Ash resource whose primary key has no `nil` or empty part, a
    non-empty string or an integer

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

  @doc """
  Detach an attachment from a record without deleting the blob or file.

  Calls the `:detach_<name>` action on the parent resource. The blob and its
  file are kept, and the blob's `updated_at` is stamped: `sweep/2` purges the
  blob once the blob resource's grace period has passed, unless an attachment
  row references it again by then. An attachment the record's resource does
  not declare is `{:error, %AshStorage.Error.NotDeclared{}}`, and no action
  runs.

  ## Options

  - `:blob_id` - (required for `has_many_attached`) which attachment to
    detach: the key of its blob, of the type of the blob resource's primary
    key, whatever that attribute is named. A value that does not cast to that
    type is refused. An attachment that does not hold that blob is left
    alone, and the call returns `{:ok, []}`: for a `has_one_attached` that
    holds another blob, for example one that replaced it meanwhile, nothing
    is detached.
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

    with {:ok, name} <- attachment_name(record, attachment_name),
         {:ok, record} <- Ash.update(record, args, action(action_opts, "detach", name)) do
      {:ok, metadata(record, name, "detached") || []}
    end
  end

  @doc """
  Detach all attachments for a given name from a record.

  Calls the `:detach_<name>` action with `all: true`. The blobs are kept as
  `detach/3` keeps them. An attachment the record's resource does not
  declare is `{:error, %AshStorage.Error.NotDeclared{}}`, and no action
  runs.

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

    with {:ok, name} <- attachment_name(record, attachment_name),
         {:ok, record} <- Ash.update(record, args, action(opts, "detach", name)) do
      {:ok, metadata(record, name, "detached") || []}
    end
  end

  @doc """
  Purge an attachment: destroy the attachment record, blob record, and file.

  Calls the `:purge_<name>` action on the parent resource. An attachment the
  record's resource does not declare is
  `{:error, %AshStorage.Error.NotDeclared{}}`, and no action runs.

  ## Options

  - `:blob_id` - (required for `has_many_attached` unless `:all` is true)
    which attachment to purge: the key of its blob, of the type of the blob
    resource's primary key, whatever that attribute is named. A value that
    does not cast to that type is refused. An attachment that does not hold
    that blob is left alone, and the call returns `{:ok, []}`: for a
    `has_one_attached` that holds another blob, for example one that
    replaced it meanwhile, nothing is purged.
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

    with {:ok, name} <- attachment_name(record, attachment_name),
         {:ok, record} <- Ash.update(record, args, action(action_opts, "purge", name)) do
      {:ok, metadata(record, name, "purged") || []}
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
  to `:stored` and counted in `restored`. A variant that an attach put back
  after this call read it is not purged either, and is counted in
  `restored` too. A blob that could not be purged, for example because its
  file could not be deleted, stays `:purging`, is logged, and is listed in
  `errors` with the action's error, such as `AshStorage.Error.PurgeRefused`
  with reason `:file_not_deleted`; a later call tries it again.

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
    references them, and put back to `:stored`, and variants that an
    attach put back after this call read them
  - `:errors` - `{blob_id, reason}` for each blob that could not be marked
    or purged; a failed purge is also logged. A later call tries both again

  With `dry_run?: true` only `:purging` and `:unattached` are counted, and
  nothing is changed.

  One call sweeps one tenant, the one in its options. A blob resource whose
  multitenancy differs from one of its attachment resources' is refused with
  `{:error, %AshStorage.Error.Invalid{reason: {:tenancy_mismatch, detail}}}`. `mix ash_storage.sweep` runs it from a shell; see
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
  Remove the variants of `blob_resource` that no declaration produces any
  more, with their files.

  A variant is stale when its name and digest are not among the variants
  that the attachments holding its source declare now: its definition
  changed, it is no longer declared, or the attachment, or the host, whose
  rows hold the source is no longer declared. Only a source that at least
  one attachment row references is judged; the variants of a source with
  none are left to `sweep/2`, which removes them with it. Rows of every
  status are taken, except one being generated whose `variant_timeout` has
  not passed, and one that an attachment row references.

  The call reads the variant rows by key, in pages of `:limit` rows (at
  least 100), until it has found `:limit` stale ones or the rows end. For
  each source it meets it reads whether a row references it and, once per
  attachment declaration, whether a row of that declaration does: right
  for a task, not for a request. Each stale variant is checked again and
  marked for purge under the lock on its source's row, which an attach
  takes when it links, so a variant that became current before the mark is
  kept. An attach that links the source after the mark puts the rows of the
  attachment's eager and `:oban` variants back, under the same lock, and
  their purge then leaves them: this call counts them in `:restored`, and
  AshOban cancels their `:purge_blob` jobs. An eager variant that the
  attach generated and whose row the purge has already removed fails that
  attach with `Ash.Error.Changes.StaleRecord`; attaching the file again
  makes it. With an AshOban trigger named `:purge_blob` the marked
  variants are left to its jobs; without it they are purged in this call,
  the file before the row, as `sweep/2` purges. One that could not be
  purged stays marked, is logged, and is taken again by a later call: such
  variants, whose file cannot be deleted, count towards `:limit` on every
  call until they are purged.

  Run it after a deploy has finished, never during one: while two versions
  of a definition are both running, each one's variants are stale to the
  other. `sweep/2` never prunes. A host that an attachment resource lists
  but that cannot be loaded, or that does not use the attachment resource,
  fails the call with `AshStorage.Error.Invalid`, reason
  `{:host_not_loaded, detail}` or `{:not_a_storage_host, detail}`, before
  anything is changed; the detail names the host.
  `mix ash_storage.variants.prune` runs it from a shell; see
  [Purging and cleanup](purging-and-cleanup.md).

  Returns `{:ok, counts}` with:

  - `:stale` - stale variants found
  - `:purged` - variants this call removed
  - `:restored` - variants this call marked that an attach made current
    again before their purge, and that were kept
  - `:errors` - `{blob_id, reason}` for each variant that could not be
    marked or purged

  With `dry_run?: true` only `:stale` is counted, and nothing is changed.

  One call prunes one tenant, the one in its options. A blob resource whose
  multitenancy differs from one of its attachment resources' is refused
  with `{:error, %AshStorage.Error.Invalid{reason: {:tenancy_mismatch,
  detail}}}`.

  ## Options

  - `:limit` - how many stale variants to take (default: 1000)
  - `:dry_run?` - count without changing anything (default: `false`)
  - `:actor` - the actor performing the operation
  - `:tenant` - the tenant
  - `:authorize?` - whether to run authorization
  - `:context` - context for the actions the call runs
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's
  """
  @spec prune_variants(Ash.Resource.t(), keyword()) ::
          {:ok,
           %{
             stale: non_neg_integer(),
             purged: non_neg_integer(),
             restored: non_neg_integer(),
             errors: [{term(), term()}]
           }}
          | {:error, term()}
  def prune_variants(blob_resource, opts \\ []),
    do: AshStorage.Pipeline.Prune.run(blob_resource, opts)

  @doc """
  Download a blob's bytes from its storage service, verifying them against
  `blob.checksum` when one is recorded, after the download, whichever
  algorithm it names. A checksum that cannot be read fails the download with
  `AshStorage.Error.Invalid`, the reason `:malformed_checksum` or
  `:unknown_checksum_algorithm`, and the blob's key.

  Analyzers and variant generation read through it, so that what they read
  is verified. `stream_download/2` reads without the check.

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
  concatenate to the stored bytes, read as it is consumed, through the
  service's `c:AshStorage.Service.stream/3`. A blob whose file is missing is
  `{:error, %AshStorage.Error.NotFound{}}`.

  Unlike `download/2`, no checksum verification happens: the bytes are
  handed to the caller before the full body is known. Use `download/2` when
  the blob's `:checksum` must be verified.

  Enumerating the result can still raise after `{:ok, _}` is returned (e.g.
  the underlying file is removed between the existence check and the first
  read), with one of the exceptions of `AshStorage.Error`. Callers that have
  already started sending a response to a client should be prepared for
  that.

  ## Options
  - `:range` - `{first, last}`: only the bytes from `first` to `last`, both
    included, counted from 0; `last` `nil` reads to the end. A service that
    does not grant `:range` returns
    `{:error, %AshStorage.Error.Unsupported{capability: :range}}`.
  - `:actor` - the current actor
  - `:tenant` - the current tenant
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's
  """
  def stream_download(blob, opts \\ []) do
    with {:ok, {service_mod, ctx}} <-
           AshStorage.Pipeline.Service.for_blob(blob, Scope.from_opts(opts)) do
      AshStorage.Pipeline.Service.stream(service_mod, blob.key, ctx, opts)
    end
  end

  @doc """
  The URL of a blob: the service's, or one that the application serves
  through `AshStorage.Plug.Blobs`.

  Returns `{:ok, url}` or `{:error, error}`. An application URL is
  `<base_url>/<token>/<filename>`: the blob resource's `base_url`, a token
  signed with its `signing_secret` that names the blob and its tenant, and
  the blob's filename, percent-encoded, which the plug does not read. Whoever
  holds the URL can fetch the file until it expires. See
  [Serving blobs through the application](serving.md#serving-blobs-through-the-application).

  ## Options

  - `:serve_through` - `:service` or `:app`. Without it, the service's URL
    when the service grants `:url`, else the application's.
  - `:disposition` - `:inline` or `:attachment`. A service URL with one needs
    the service's `:url_disposition`, else the result is
    `AshStorage.Error.Unsupported`. An application URL carries it to the
    plug, whose `:inline` list still decides whether a file is shown in the
    page.
  - `:expires_in` - seconds the URL is valid, a positive integer. An
    application URL lives that long, longer or shorter than the blob
    resource's `app_url_lifetime`, which is the default; a mount's
    `:max_lifetime_seconds` is what refuses a URL. For a service URL it is
    an upper limit: the URL lives the shorter of it and the service's
    lifetime. A service that cannot limit its URL, such as Azure with a
    configured SAS token, returns `AshStorage.Error.Unsupported`, and one
    whose URLs never expire, such as an unsigned Disk URL or the plain URL
    of an S3 object, ignores it.
  - `:actor` - the current actor
  - `:tenant` - the current tenant; without one, the tenant of the blob's row
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's

  An application URL without a `base_url` or a `signing_secret` on the blob
  resource is `AshStorage.Error.Invalid` with the reason `:missing_base_url`
  or `:missing_signing_secret`; a configured `base_url` of the wrong form,
  `:invalid_base_url`. Raises `ArgumentError` on an option of the wrong form.
  """
  @spec blob_url(struct(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def blob_url(blob, opts \\ []) do
    AshStorage.Pipeline.BlobUrl.url(blob, Scope.from_opts(opts), opts)
  end

  @doc """
  Generate a variant of a record's attached files now, and return when it
  exists.

  For a `has_one_attached`, returns `{:ok, variant_blob}`, or `{:ok, nil}`
  when no file is attached or the variant does not accept it. A file whose
  `content_type` a field policy hides from the caller counts as one the
  variant does not accept. For a
  `has_many_attached`, returns `{:ok, [variant_blob]}`: the variants of the
  files the variant accepts, in the order the attachment loads its files. A
  variant that is ready is returned as it is. The first failure stops the
  call and is returned.

  A variant is generated as an attach generates it: a variant that failed
  before is tried again at once. A variant another call is generating is
  waited for, for each file up to `:wait_seconds`, and then the call
  returns `AshStorage.Error.VariantUnavailable` with the reason
  `:in_progress`; for a transform that fails or returns what the library
  refuses, the reason is `:transform_failed`. The wait reads the variant's
  row again every 250 ms and holds no lock and no transaction open; called
  inside a transaction you opened, the claims are written in it. A variant
  that a background job found not applicable to the file is left as it is,
  as for a file the variant does not accept.

  The attachment and its blobs are read as the caller, with the options
  below; the variant's row is written as the library's calls write. See
  [Generating a variant now](variants.md#generating-a-variant-now).

  Returns `{:error, %AshStorage.Error.NotDeclared{}}` for an attachment or
  a variant the resource does not declare.

  ## Options

  - `:wait_seconds` - how long to wait for a variant another call is
    generating, a non-negative integer (default: 15)
  - `:actor` - the actor performing the operation
  - `:tenant` - the tenant
  - `:authorize?` - whether to run authorization
  - `:context` - context for the read
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's
  """
  @spec ensure_variant(Ash.Resource.record(), atom(), atom(), keyword()) ::
          {:ok, struct() | [struct()] | nil} | {:error, term()}
  def ensure_variant(%resource{} = record, attachment_name, variant_name, opts \\ []) do
    {wait_seconds, opts} = Keyword.pop(opts, :wait_seconds, 15)
    wait_ms = wait_seconds!(wait_seconds) * 1000
    scope = Scope.from_opts(opts)

    with {:ok, target} <- Pipeline.resolve(resource, attachment_name),
         {:ok, variant_def} <- ensure_variant_def(target, variant_name),
         {:ok, record} <- Ash.load(record, [{target.attachment.name, :blob}], read_opts(opts)) do
      # the generation runs as the library's calls run
      scope = %{scope | authorize?: false}
      generate = &ensure_one(&1, variant_def, target, scope, wait_ms)

      case Map.get(record, target.attachment.name) do
        attachments when is_list(attachments) -> ensure_many(attachments, generate)
        attachment -> generate.(attachment)
      end
    end
  end

  defp wait_seconds!(seconds) when is_integer(seconds) and seconds >= 0, do: seconds

  defp wait_seconds!(other) do
    raise ArgumentError,
          "invalid :wait_seconds option #{inspect(other)}. Expected a non-negative integer"
  end

  defp ensure_variant_def(target, variant_name) do
    case Enum.find(target.attachment.variants || [], &(&1.name == variant_name)) do
      nil ->
        {:error,
         %AshStorage.Error.NotDeclared{
           resource: target.resource,
           kind: :variant,
           name: variant_name
         }}

      variant_def ->
        {:ok, variant_def}
    end
  end

  # The caller's read: no library context, so policies apply as to any read
  defp read_opts(opts) do
    opts
    |> Keyword.take([:actor, :tenant, :authorize?, :context, :scope, :tracer])
    |> Keyword.put(:reuse_values?, false)
  end

  defp ensure_many(attachments, generate) do
    attachments
    |> Enum.reduce_while({:ok, []}, fn attachment, {:ok, variants} ->
      case generate.(attachment) do
        {:ok, nil} -> {:cont, {:ok, variants}}
        {:ok, variant} -> {:cont, {:ok, [variant | variants]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, variants} -> {:ok, Enum.reverse(variants)}
      error -> error
    end
  end

  # No file, or a blob the caller may not read
  defp ensure_one(nil, _variant_def, _target, _scope, _wait_ms), do: {:ok, nil}
  defp ensure_one(%{blob: nil}, _variant_def, _target, _scope, _wait_ms), do: {:ok, nil}

  defp ensure_one(%{blob: blob}, variant_def, target, scope, wait_ms) do
    case AshStorage.VariantGenerator.generate_or_wait(
           blob,
           variant_def,
           target,
           scope,
           :ensure,
           wait_ms
         ) do
      {:ok, variant} ->
        {:ok, variant}

      {:error, reason} when reason in [:not_accepted, :not_applicable] ->
        {:ok, nil}

      {:error, reason} ->
        {:error, AshStorage.Error.VariantUnavailable.from(reason, blob, variant_def.name)}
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
  `{:error, %AshStorage.Error.NotDeclared{kind: :analyzer}}`; a blob whose
  row is gone is `{:error, %Ash.Error.Query.NotFound{}}`.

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
