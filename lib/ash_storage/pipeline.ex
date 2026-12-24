defmodule AshStorage.Pipeline do
  @moduledoc false
  # The steps of attaching, replacing, detaching and purging a file, shared by
  # every way of doing so. Each step takes an explicit `Pipeline.Scope`.

  # ash_oban is optional: a trigger exists only where it is present
  @compile {:no_warn_undefined, [{AshOban, :run_trigger, 3}, {AshOban, :run_triggers, 3}]}

  require Ash.Query
  require Logger

  alias AshStorage.Info

  alias AshStorage.Pipeline.{
    Analysis,
    BlobKey,
    Lock,
    Owner,
    Purge,
    Rows,
    Rules,
    Scope,
    SignedId,
    Source,
    Target,
    Triggers
  }

  alias AshStorage.Service.Context

  @doc """
  Resolves an attachment of `resource` by name, an atom or a string. A
  name the resource does not declare is `AshStorage.Error.NotDeclared`;
  no atom is made from a string.
  """
  @spec resolve(Ash.Resource.t(), atom() | String.t()) ::
          {:ok, Target.t()} | {:error, AshStorage.Error.NotDeclared.t()}
  def resolve(resource, attachment_name) do
    case attachment(resource, attachment_name) do
      {:ok, attachment} ->
        service =
          case Info.service_for_attachment(resource, attachment) do
            {:ok, service} -> service
            :error -> nil
          end

        attachment_resource = Info.storage_attachment_resource!(resource)

        {:ok,
         %Target{
           resource: resource,
           attachment: attachment,
           service: service,
           blob_resource: Info.storage_blob_resource!(resource),
           attachment_resource: attachment_resource,
           owner: Owner.new(resource, attachment_resource)
         }}

      :error ->
        {:error,
         %AshStorage.Error.NotDeclared{
           resource: resource,
           kind: :attachment,
           name: attachment_name
         }}
    end
  end

  defp attachment(resource, name) when is_binary(name) do
    case Enum.find(Info.attachments(resource), &(Atom.to_string(&1.name) == name)) do
      nil -> :error
      attachment -> {:ok, attachment}
    end
  end

  defp attachment(resource, name), do: Info.attachment(resource, name)

  @doc """
  Creates the blob row of `source` under the target's attachment, `:pending`,
  uploads the file, and moves the row to `:stored`. The key comes from the
  attachment's `path`, called with `changeset`, and ends in the extension of
  the source's content type. A key that breaks the rules
  or that another file has fails before anything is uploaded.

  A failure once the row exists, a failed upload included, returns the blob
  as well, for the caller to remove with whatever the service stored: a
  service can store the file, or part of it, and still return an error.
  """
  @spec store(Source.t(), Target.t(), Scope.t(), Ash.Changeset.t() | nil) ::
          {:ok, struct(), :stored} | {:error, term()} | {:error, term(), struct()}
  def store(%Source{} = source, %Target{} = target, %Scope{} = scope, changeset) do
    with {:ok, {service_mod, ctx}} <- AshStorage.Pipeline.Service.for_target(target, scope),
         checksum = if(logical_checksum?(service_mod, ctx), do: source.checksum),
         {:ok, key} <-
           AshStorage.resolve_key(target.attachment, ctx, changeset, source.content_type),
         :ok <- check_key_free(target, key, scope),
         # The row comes first, so that an object in the service always has
         # one and a key the insert refuses has uploaded nothing
         {:ok, blob} <-
           Rows.create_blob(
             target.blob_resource,
             %{
               key: key,
               filename: source.filename,
               content_type: source.content_type,
               byte_size: source.byte_size,
               checksum: checksum,
               service_name: AshStorage.Pipeline.Service.stored_name(target.service),
               metadata: source.metadata
             },
             :pending,
             Scope.to_opts(scope)
           ) do
      upload(blob, source, service_mod, ctx, scope)
    end
  end

  defp upload(blob, source, service_mod, ctx, scope) do
    service_source = Source.to_service(source)

    case AshStorage.Pipeline.Service.upload(service_mod, blob.key, service_source, ctx) do
      {:ok, service_state} ->
        case Rows.store_blob(blob, service_state, Scope.to_opts(scope)) do
          {:ok, blob} ->
            {:ok, blob, :stored}

          # the caller deletes the file with the state the service keeps for it
          {:error, reason} ->
            ash_storage = AshStorage.Pipeline.State.put_service(blob.ash_storage, service_state)
            {:error, reason, %{blob | ash_storage: ash_storage}}
        end

      {:error, reason} ->
        {:error, reason, blob}
    end
  end

  # A key from the attachment's `path` can be one another file already has.
  # The insert would refuse it too, but inside a transaction the caller
  # opened the refused insert aborts that transaction, and the action fails
  # with the identity's error instead of `:taken`. So it is looked up first.
  # Generated keys are random and skip the query. The read sees every row in
  # the scope's tenant, whatever the caller may read.
  defp check_key_free(%Target{attachment: %{path: path}}, _key, _scope)
       when path in [nil, ""],
       do: :ok

  defp check_key_free(target, key, scope) do
    service_name = AshStorage.Pipeline.Service.stored_name(target.service)

    target.blob_resource
    |> Ash.Query.filter(service_name == ^service_name and key == ^key)
    |> Ash.Query.limit(1)
    |> Ash.read(Scope.to_opts(scope, action: :read_blobs, authorize?: false))
    |> case do
      {:ok, []} -> :ok
      {:ok, [_ | _]} -> {:error, %AshStorage.Error.Invalid{key: key, reason: :taken}}
      {:error, _} = error -> error
    end
  end

  @doc """
  Records the target's eager analyzers on `blob` and runs them on `source`.
  With `:remote` the bytes come from the blob's service, for a direct
  upload. The analyzers that run in the background are recorded by
  `analyze_later/3`, once the blob is linked.
  """
  @spec analyze(struct(), Source.t() | :remote, Target.t(), Scope.t()) ::
          {:ok, struct()} | {:error, term()}
  def analyze(blob, source, %Target{} = target, %Scope{} = scope) do
    with {:ok, blob} <- Analysis.init(blob, target, :eager, scope) do
      Analysis.run_eager(blob, source, target, scope)
    end
  end

  @doc """
  Records the target's `analyze: :oban` analyzers on `blob` as pending, and
  marks the blob for the analyzer job. Called after `link/5`, in the
  transaction that writes the attachment row, so that the mark and the row
  commit together: a job that ran between them would find no declaration
  for the analyzer.
  """
  @spec analyze_later(struct(), Target.t(), Scope.t()) :: {:ok, struct()} | {:error, term()}
  def analyze_later(blob, %Target{} = target, %Scope{} = scope),
    do: Analysis.init(blob, target, :background, scope)

  @doc """
  Takes a blob that was uploaded directly to the service, named by a signed
  blob id.

  The id must have been signed for the target's attachment, in the scope's
  tenant and, when it binds one, for the scope's actor, else the result is
  `{:error, :invalid_signed_blob_id}`, or `{:error, :expired_signed_blob_id}`
  for an id that is valid but expired. Nothing is read before the id is
  verified. A blob that is not found with `scope`, is a variant or is
  `:purging` is `:invalid_signed_blob_id` too. A read that is forbidden
  returns that error as it is; one that fails for another reason, which
  says nothing about the id, is logged, and its error returned.
  When `record` already links this blob under the target's attachment it is
  `:linked`, and nothing else is asked.

  Otherwise the blob is held to the attachment's rules
  (`AshStorage.Pipeline.Rules`): by its content type, and by its size where
  the row knows it, that is a `:stored` blob's or the size a `:pending`
  blob declared. A blob refused there is kept as it is. Then the service reports the object with `head/2`. A
  `:pending` blob prepared with its size declared must have that size, the
  declared content type when the service reports one, and a size within
  the attachment's limit; one prepared before the size was declared, a size
  within the limit. A declared checksum must be the service's, in the same
  algorithm; an empty one is filled in from it. A `:pending` blob becomes
  `:stored` with the reported size in the same update. When a `:pending`
  blob does not match, its object is deleted and its row stays `:pending`,
  so that the client can send the right file to the same target and attach
  the same signed id, and the sweep removes the row once its grace period
  has passed; the result is `{:error, {:upload_mismatch, vars}}`, the rule
  it breaks, or `AshStorage.Error.ChecksumMismatch`. A `:stored` blob's
  object is never deleted here.
  """
  @spec adopt(term(), Target.t(), Scope.t(), struct() | nil) ::
          {:ok, struct(), :adopted | :linked} | {:error, term()}
  def adopt(signed_id, %Target{} = target, %Scope{} = scope, record) do
    with {:ok, blob_ref} <- verify_signed_id(signed_id, target, scope),
         {:ok, blob} <- fetch_adoptable(blob_ref, target, scope) do
      case linked?(blob, record, target, scope) do
        {:ok, true} ->
          {:ok, blob, :linked}

        {:ok, false} ->
          with :ok <- check_rules(blob, target),
               {:ok, blob} <- confirm(blob, target, scope),
               do: {:ok, blob, :adopted}

        {:error, _} = error ->
          error
      end
    end
  end

  # A blob attached by its signed id is held to the rules of the attachment
  # it comes to, which can be stricter than the ones it was prepared or
  # stored under, by what its row knows before the service is asked: the
  # size of a stored blob, and the declared size of a pending one prepared
  # with it. A pending blob prepared before the size was declared is held
  # to the limit by the size the service reports.
  defp check_rules(blob, target) do
    known_size =
      blob.state == :stored or
        (blob.state == :pending and not is_nil(AshStorage.Pipeline.State.upload(blob)))

    facts = %{content_type: blob.content_type}
    facts = if known_size, do: Map.put(facts, :byte_size, blob.byte_size), else: facts

    Rules.check(target.attachment, facts)
  end

  defp verify_signed_id(signed_id, target, scope) do
    case SignedId.verify(signed_id, target, scope) do
      {:ok, blob_ref} -> {:ok, blob_ref}
      {:error, :expired} -> {:error, :expired_signed_blob_id}
      {:error, :invalid} -> {:error, :invalid_signed_blob_id}
    end
  end

  defp fetch_adoptable(blob_ref, target, scope) do
    case Ash.get(target.blob_resource, blob_ref, Scope.to_opts(scope, action: :read_blobs)) do
      {:ok, %{variant_of_blob_id: nil, state: state} = blob} when state != :purging ->
        {:ok, blob}

      {:ok, _variant_or_purging} ->
        {:error, :invalid_signed_blob_id}

      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}} ->
        {:error, :invalid_signed_blob_id}

      # the answer to the caller, and not a failure: a client could
      # otherwise write to the log at will
      {:error, %Ash.Error.Forbidden{} = error} ->
        {:error, error}

      {:error, error} ->
        Logger.error(
          "AshStorage could not read the blob #{inspect(blob_ref)} of " <>
            "#{inspect(target.blob_resource)}, which a signed blob id names: " <>
            Exception.message(error)
        )

        {:error, error}
    end
  end

  defp linked?(_blob, nil, _target, _scope), do: {:ok, false}

  defp linked?(blob, record, target, scope) do
    with {:ok, rows} <- attachments(record, target, scope, blob_id: BlobKey.value(blob)) do
      {:ok, rows != []}
    end
  end

  # What the service says about the upload, written in one update together
  # with the move from `:pending` to `:stored`. A blob that is `:stored`
  # already, adopted by a second record, keeps its state, and gets the
  # reported checksum only if its row has none. An upload that is not found
  # may still be on its way; one that does not match is deleted, and the
  # row is left pending for the right one or the sweep.
  defp confirm(blob, target, scope) do
    with {:ok, {service_mod, ctx}} <- AshStorage.Pipeline.Service.for_blob(blob, scope, target),
         {:ok, head} <- service_mod.head(blob.key, ctx) do
      case check_upload(blob, head, target, service_mod, ctx) do
        {:ok, changes} ->
          if changes == %{},
            do: {:ok, blob},
            else: Rows.update_blob(blob, :update_blob, changes, Scope.to_opts(scope))

        {:error, reason} = error ->
          if blob.state == :pending and refused_upload?(reason),
            do: delete_upload(blob, service_mod, ctx)

          error
      end
    end
  end

  # A failed deletion is logged: the sweep deletes the key with the row
  defp delete_upload(blob, service_mod, ctx) do
    with {:error, message} <- Purge.delete_file({service_mod, ctx, blob.key}) do
      Logger.warning(
        "AshStorage could not delete the upload of the blob #{inspect(BlobKey.value(blob))} " <>
          "of #{inspect(blob.__struct__)} that does not match what was declared: " <> message
      )
    end
  end

  defp refused_upload?({:upload_mismatch, _vars}), do: true
  defp refused_upload?({:upload_rule, _rule, _vars}), do: true
  defp refused_upload?(%AshStorage.Error.ChecksumMismatch{}), do: true
  defp refused_upload?(_reason), do: false

  # A declared checksum is checked whether or not the service grants
  # `:logical_checksum`; without the grant none is kept on the row
  defp check_upload(blob, head, target, service_mod, ctx) do
    with :ok <- compare_upload(blob, head, target),
         {:ok, changes} <- compare_checksum(blob, head.checksum, ctx) do
      changes =
        cond do
          logical_checksum?(service_mod, ctx) -> changes
          is_nil(blob.checksum) -> Map.delete(changes, :checksum)
          true -> Map.put(changes, :checksum, nil)
        end

      {:ok, stored_changes(blob, head, changes)}
    end
  end

  # A pending blob becomes stored with the size the service reports
  defp stored_changes(%{state: :stored}, _head, changes), do: changes

  defp stored_changes(_blob, %{byte_size: nil}, changes),
    do: Map.put(changes, :state, :stored)

  defp stored_changes(_blob, head, changes),
    do: Map.merge(changes, %{state: :stored, byte_size: head.byte_size})

  # A stored blob was compared when it became stored; one whose row holds
  # no size is held to the limit by the size the service reports. A pending
  # blob prepared with its size declared, which the `"upload"` entry of its
  # state tells, is compared with what it declared; one prepared before,
  # with the limit only.
  defp compare_upload(%{state: :stored, byte_size: nil}, head, target),
    do: Rules.check(target.attachment, %{byte_size: head.byte_size})

  defp compare_upload(%{state: :stored}, _head, _target), do: :ok

  defp compare_upload(blob, head, target) do
    with :ok <- compare_kind(head) do
      if AshStorage.Pipeline.State.upload(blob) do
        with :ok <- compare(:byte_size, blob.byte_size, head.byte_size),
             :ok <- Rules.check(target.attachment, %{byte_size: head.byte_size}) do
          compare_type(blob.content_type, head.content_type)
        end
      else
        Rules.check(target.attachment, %{byte_size: head.byte_size})
      end
    end
  end

  # An object the service's targets do not store, such as an Azure blob
  # that is not a block blob or that a copy created
  defp compare_kind(%{mismatch: {reason, expected, actual}}),
    do: mismatch(reason, expected, actual)

  defp compare_kind(_head), do: :ok

  defp compare(_reason, value, value), do: :ok
  defp compare(reason, expected, actual), do: mismatch(reason, expected, actual)

  # A service that reports no content type is not compared
  defp compare_type(_declared, nil), do: :ok

  defp compare_type(declared, reported) do
    declared = declared || "application/octet-stream"

    if Rules.normalize_type(declared) == Rules.normalize_type(reported),
      do: :ok,
      else: mismatch(:content_type, declared, reported)
  end

  defp mismatch(reason, expected, actual),
    do: {:error, {:upload_mismatch, [reason: reason, expected: expected, actual: actual]}}

  @doc false
  # Whether the blob's row keeps a checksum of the bytes for this service
  @spec logical_checksum?(module(), Context.t()) :: boolean()
  def logical_checksum?(service_mod, ctx),
    do: AshStorage.Pipeline.Service.granted?(service_mod, ctx, :logical_checksum)

  # What the row declares against what the service reports: nothing
  # declared takes the service's checksum, if any; a declared checksum must
  # equal the service's in the same algorithm. A blob that is `:stored`
  # already was confirmed when it became stored, so a second record
  # adopting it compares where the service reports the same algorithm and
  # passes otherwise, as for a row written before the upgrade with an MD5.
  # For a pending blob another algorithm, or none, is a mismatch.
  defp compare_checksum(blob, reported, ctx) do
    case AshStorage.Checksum.parse(blob.checksum) do
      {:ok, nil} when is_nil(reported) ->
        {:ok, %{}}

      {:ok, nil} ->
        {:ok, %{checksum: AshStorage.Checksum.tag(elem(reported, 0), elem(reported, 1))}}

      {:ok, ^reported} ->
        {:ok, %{}}

      {:ok, {algorithm, declared}} ->
        compare_declared(blob, algorithm, declared, reported, ctx)

      {:error, _} = error ->
        error
    end
  end

  defp compare_declared(blob, algorithm, declared, {algorithm, actual}, ctx) do
    {:error,
     %AshStorage.Error.ChecksumMismatch{
       service: ctx.service,
       operation: :head,
       key: blob.key,
       algorithm: algorithm,
       expected: declared,
       actual: actual
     }}
  end

  defp compare_declared(%{state: :stored}, _algorithm, _declared, _reported, _ctx),
    do: {:ok, %{}}

  # The service reports no checksum in the declared algorithm, so the upload
  # cannot be shown to be the declared one
  defp compare_declared(blob, algorithm, declared, _reported, ctx) do
    {:error,
     %AshStorage.Error.ChecksumMismatch{
       service: ctx.service,
       operation: :head,
       key: blob.key,
       algorithm: algorithm,
       expected: declared,
       actual: nil
     }}
  end

  @doc """
  Links `blob` to `record`. A row that already links them is kept, and
  `kept?` says so. For a `has_one` the other rows are removed through
  `unlink/4`, and the blobs that marks for purge are returned as `marked`. When the action has
  just created `record`, its analyzers learn the record's key here.

  Before any row is removed or written, under the lock on the blob's row,
  it keeps the attachment's variants of the blob through `keep_variants/4`,
  with `generated`, the eager variants the attach generated before its
  transaction; an attach that generated none passes `[]`. A refusal there
  leaves every row as it was, also where the data layer has no
  transactions.
  """
  @spec link(struct(), struct(), Target.t(), Scope.t(), [atom()]) ::
          {:ok,
           %{
             attachment: struct(),
             blob: struct(),
             marked: [struct()],
             kept?: boolean()
           }}
          | {:error, term()}
  def link(record, blob, %Target{} = target, %Scope{} = scope, generated) do
    # A row written through an attachment resource that its blob resource
    # cannot find would not keep its blob
    AshStorage.Registry.ensure!(target.attachment_resource, target.blob_resource)

    with :ok <- lock_stored(blob, scope),
         :ok <- keep_variants(blob, target, scope, generated),
         {:ok, existing} <- attachments(record, target, scope, link_filters(target, blob)),
         blob_id = BlobKey.value(blob),
         {linked, others} = Enum.split_with(existing, &(&1.blob_id == blob_id)),
         {:ok, marked} <- replace(others, target, scope),
         {:ok, attachment} <- keep_or_insert(linked, record, blob, target, scope) do
      {:ok, %{attachment: attachment, blob: blob, marked: marked, kept?: linked != []}}
    end
  end

  # A blob whose last attachment a concurrent action is removing may be gone
  # or marked for purge once that action commits. The lock waits for it, and
  # only a blob still `:stored` is linked.
  defp lock_stored(blob, scope) do
    case Lock.blob(blob, scope) do
      {:ok, %{state: :stored}} -> :ok
      {:ok, _} -> {:error, :blob_not_found}
      {:error, _} = error -> error
    end
  end

  # A has_many replaces nothing, so only a row for this blob matters
  defp link_filters(%Target{attachment: %{type: :one}}, _blob), do: []

  defp link_filters(%Target{attachment: %{type: :many}}, blob),
    do: [blob_id: BlobKey.value(blob)]

  defp replace(others, %Target{attachment: %{type: :one}} = target, scope) do
    with {:ok, %{marked: marked}} <- unlink(others, :purge, target, scope) do
      {:ok, marked}
    end
  end

  defp replace(_others, %Target{attachment: %{type: :many}}, _scope), do: {:ok, []}

  defp keep_or_insert([attachment | _], _record, _blob, _target, _scope), do: {:ok, attachment}

  defp keep_or_insert([], record, blob, target, scope),
    do: insert_attachment(record, blob, target, scope)

  @doc """
  Generates the attachment's eager variants of `blob`, in the order they are
  declared, and stops at the first that fails. A variant that does not accept
  the blob's content type is skipped, and so is one that another call is
  generating or has taken over from this one. A variant that failed before
  is tried again. Runs before the action's transaction, so the claims and
  the generation hold no lock of the action's. Returns the names of the
  variants it got, for `link/5` to find again.
  """
  @spec generate_eager(struct(), Target.t(), Scope.t()) :: {:ok, [atom()]} | {:error, term()}
  def generate_eager(blob, %Target{} = target, %Scope{} = scope) do
    target
    |> variants(:eager)
    |> Enum.reduce_while({:ok, []}, fn variant, {:ok, generated} ->
      case AshStorage.VariantGenerator.generate(blob, variant, target, scope, :attach) do
        {:ok, _variant_blob} ->
          {:cont, {:ok, generated ++ [variant.name]}}

        {:error, reason} when reason in [:not_accepted, :not_claimable, :claim_lost] ->
          {:cont, {:ok, generated}}

        {:error, reason} ->
          {:halt, {:error, AshStorage.Error.VariantUnavailable.from(reason, blob, variant.name)}}
      end
    end)
  end

  @doc """
  Keeps the rows of the attachment's eager and background variants of a
  blob that `link/5` is about to link, in its transaction and under the
  lock on the blob's row that it holds: a row that a prune marked for purge in
  the meantime is put back. An eager variant in `generated`, which
  `generate_eager/3` got before the transaction, whose row is gone fails
  the attach: it is made by attaching the file again. A background
  variant's missing row is left to `start_background/3`, which writes it,
  once the blob is linked.
  """
  @spec keep_variants(struct(), Target.t(), Scope.t(), [atom()]) :: :ok | {:error, term()}
  def keep_variants(blob, %Target{} = target, %Scope{} = scope, generated) do
    variant_defs = variants(target, :eager) ++ variants(target, :oban)

    with {:ok, missing} <- AshStorage.VariantGenerator.keep(blob, variant_defs, scope) do
      case Enum.filter(missing, &(&1 in generated)) do
        [] ->
          :ok

        # the row was removed meanwhile: attaching the blob again makes it
        [name | _] ->
          {:error,
           Ash.Error.Changes.StaleRecord.exception(
             resource: target.blob_resource,
             filter: %{variant_of_blob_id: BlobKey.value(blob), variant_name: to_string(name)}
           )}
      end
    end
  end

  @doc """
  Starts what the attachment's background work needs once the blob is
  linked: a `:pending` row for each `generate: :oban` variant that has none
  (a `:failed` one is put back to `:pending`), and a job for each of those
  rows and for the `analyze: :oban` analyzers. Called after `link/5`, in the
  transaction that writes the attachment row and holds the lock on the
  blob's row, so that the rows, the jobs and the attachment row commit
  together; both read the blob as it is under that lock, not the copy the
  hook has.
  """
  @spec start_background(struct(), Target.t(), Scope.t()) :: {:ok, struct()} | {:error, term()}
  def start_background(blob, %Target{} = target, %Scope{} = scope) do
    # the link step holds the lock already; taking it again is free
    with {:ok, blob} <- Lock.blob(blob, scope),
         {:ok, pending} <-
           AshStorage.VariantGenerator.pend(blob, variants(target, :oban), target, scope) do
      job_opts = Scope.job_opts(scope, target.blob_resource)

      if blob.pending_analyzers and
           Enum.any?(target.attachment.analyzers || [], &(&1.analyze == :oban)) do
        AshOban.run_trigger(blob, :run_pending_analyzers, job_opts)
      end

      for row <- pending, do: AshOban.run_trigger(row, :generate_variant, job_opts)

      {:ok, blob}
    end
  end

  defp variants(%Target{attachment: attachment}, generate),
    do: Enum.filter(attachment.variants || [], &(&1.generate == generate))

  @doc """
  The attachment rows of `record` under the target's attachment, with their
  blobs loaded. `filters` narrows them further, for example `blob_id: id`.
  """
  @spec attachments(struct(), Target.t(), Scope.t(), keyword()) ::
          {:ok, [struct()]} | {:error, term()}
  def attachments(record, %Target{} = target, %Scope{} = scope, filters \\ []) do
    filter = Owner.keys(target, record) ++ filters

    target.attachment_resource
    |> Ash.Query.filter(^filter)
    |> Ash.Query.load(blob: Scope.related(scope, target.blob_resource))
    |> Ash.read(Scope.to_opts(scope, action: :read_attachments))
  end

  @doc """
  The attachments a detach or purge acts on: those holding `blob_id`, or
  all of them with `all?`. A `has_one` without `blob_id` gives its
  attachment; a `has_one` that holds another blob gives none, so that a
  call for a file that was replaced meanwhile leaves the new one alone.
  `blob_id` is the action's argument, cast to the type of the blob
  resource's key.
  """
  @spec select([struct()], Target.t(), term(), boolean()) ::
          {:ok, [struct()]} | {:error, Exception.t()}
  def select(attachments, %Target{}, _blob_id, true), do: {:ok, attachments}

  def select(attachments, %Target{attachment: %{type: :one}}, nil, _all?),
    do: {:ok, attachments}

  def select(attachments, %Target{}, blob_id, _all?) when not is_nil(blob_id),
    do: {:ok, Enum.filter(attachments, &(&1.blob_id == blob_id))}

  def select(_attachments, %Target{attachment: %{type: :many}} = target, nil, _all?) do
    {:error,
     Ash.Error.Changes.Required.exception(
       field: :blob_id,
       type: :argument,
       resource: target.resource
     )}
  end

  @doc """
  Removes attachment rows, and with them each blob no other row references.

  - `:detach` removes the attachment rows only, and stamps each blob's
    `updated_at`, so that the blob's age counts from its detach.
  - `:purge` also marks each blob that no row references any more for purge
    (`:purging`). With an AshOban trigger named `:purge_blob` the trigger's
    job is enqueued for it; otherwise the caller runs the purge after its
    transaction (see `AshStorage.Pipeline.Hooks.purge_after_transaction/2`).
  """
  @spec unlink([struct()], :detach | :purge, Target.t(), Scope.t()) ::
          {:ok, %{attachments: [struct()], marked: [struct()]}} | {:error, term()}
  def unlink(attachments, mode, %Target{} = target, %Scope{} = scope)
      when mode in [:detach, :purge] do
    attachments
    |> Enum.reduce_while({:ok, %{attachments: [], marked: []}}, fn attachment, {:ok, acc} ->
      case unlink_one(attachment, mode, scope) do
        {:ok, destroyed, marked} ->
          {:cont,
           {:ok, %{attachments: [destroyed | acc.attachments], marked: acc.marked ++ marked}}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, %{marked: [_ | _] = marked}} = ok ->
        if Triggers.declared?(target.blob_resource, :purge_blob) do
          AshOban.run_triggers(marked, :purge_blob, Scope.job_opts(scope, target.blob_resource))
        end

        ok

      other ->
        other
    end
  end

  defp unlink_one(attachment, mode, scope) do
    destroy_opts = Scope.to_opts(scope, action: :destroy_attachment, return_destroyed?: true)

    with {:ok, destroyed} <- Ash.destroy(attachment, destroy_opts) do
      if mode == :detach do
        stamp(destroyed, attachment.blob, scope)
      else
        release(destroyed, attachment.blob, scope)
      end
    end
  end

  # A detached blob's age counts from its detach, however long ago it was
  # created
  defp stamp(destroyed, nil, _scope), do: {:ok, destroyed, []}

  defp stamp(destroyed, blob, scope) do
    with {:ok, _blob} <- Rows.touch_blob(blob, Scope.to_opts(scope)), do: {:ok, destroyed, []}
  end

  # The blob row can already be gone, for example after a manual delete; then
  # there is nothing left to remove.
  defp release(destroyed, nil, _scope), do: {:ok, destroyed, []}

  defp release(destroyed, blob, scope) do
    case Purge.release(blob, scope) do
      {:ok, :marked, blob} -> {:ok, destroyed, [blob]}
      {:ok, :kept} -> {:ok, destroyed, []}
      {:error, _} = error -> error
    end
  end

  defp insert_attachment(record, blob, %Target{} = target, %Scope{} = scope) do
    # `single` makes the attachment resource's identity allow one row of a
    # `has_one_attached` per record and name
    single = if target.attachment.type == :one, do: true
    params = Map.new(Owner.keys(target, record) ++ [blob_id: BlobKey.value(blob), single: single])

    Rows.create_attachment(
      target.attachment_resource,
      params,
      Scope.to_opts(scope)
    )
  end
end
