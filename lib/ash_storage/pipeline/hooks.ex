defmodule AshStorage.Pipeline.Hooks do
  @moduledoc false
  # Which step runs in which changeset hook. The file is uploaded, or a
  # direct upload confirmed, before the action's transaction, so that no
  # transaction is held open for the service; what that step found travels
  # to the later hooks in the changeset's context. Blobs that a replacement
  # or a removal marks for purge travel from `after_action` to
  # `after_transaction` on the record's metadata: an `after_action` hook
  # cannot change the changeset, and on failure `after_transaction` receives
  # the changeset from before the transaction.

  alias AshStorage.Pipeline
  alias AshStorage.Pipeline.{Lock, Purge, Rules, Scope, Source, Triggers}

  @state :__ash_storage__
  @marked :__ash_storage_marked__

  @doc """
  Attaches a file to the record written by the action.

  `input` is `{:upload, io, source_opts}`, bytes to upload, or
  `{:blob, signed_id}`, a blob uploaded directly to the service, named by a
  signed blob id. Either is stored or confirmed, run through its eager
  analyzers, and its eager variants generated, before the action's transaction, so that a signed
  id that cannot be used or a failing variant fails before anything is
  written. Such an id is an `InvalidArgument` error on `:argument`. An upload creates its blob row `:pending`
  first and makes it `:stored` once the file is in the service. The blob is
  linked to the record, its background analyzers recorded, and its
  background jobs started, after the write, in the action's transaction. A
  blob the record already has under this attachment is only linked again.

  When the action fails, a blob this attach created is purged after the
  transaction, with its variants, and a blob adopted from a direct upload
  stays `:stored`, to be attached again. Inside a transaction someone else
  opened the action has no "before" or "after" of its transaction: the first
  step runs before the action instead, and an attach that fails in its own
  hooks deletes the files it uploaded before it returns the error. A
  rollback of that transaction leaves them.

  Options:

  - `:argument` - the action argument the input came from; tells apart two
    attachments made by the same action
  - `:metadata_keys` - `{blob_key, attachment_key}`, the metadata keys under
    which the result carries the blob and the attachment row
  """
  @spec attach(
          Ash.Changeset.t(),
          map(),
          atom(),
          {:upload, term(), keyword()} | {:blob, term()},
          keyword()
        ) :: Ash.Changeset.t()
  def attach(changeset, context, attachment_name, input, opts) do
    key = {attachment_name, Keyword.fetch!(opts, :argument)}
    {blob_key, attachment_key} = Keyword.fetch!(opts, :metadata_keys)
    nested? = nested?(changeset)
    prepare = &prepare(&1, context, key, attachment_name, input)
    link = &link(&1, &2, context, key, {blob_key, attachment_key}, nested?)

    if nested? do
      # The record's lock comes before the eager variants' claims, for any
      # attachment: a claim keeps the source blob's row locked until the
      # caller's transaction ends, and an attach of that blob to this record,
      # which holds the record's row, takes the blob's in its link step
      changeset
      |> lock_record(context, attachment_name, [:one, :many])
      |> Ash.Changeset.before_action(fn changeset ->
        changeset |> prepare.() |> discard_files_unless_valid(context)
      end)
      |> Ash.Changeset.after_action(fn changeset, record ->
        with {:error, _} = error <- link.(changeset, record) do
          discard_files(changeset, context)
          error
        end
      end)
    else
      changeset
      |> Ash.Changeset.before_transaction(fn changeset ->
        changeset |> lock_in_open_transaction(context) |> prepare.()
      end)
      |> lock_record(context, attachment_name, [:one])
      |> Ash.Changeset.after_action(link)
      |> compensate_after_transaction(context, key)
      |> purge_after_transaction(context)
    end
  end

  # Attaches to one `has_one_attached` of a record replace one another. Each
  # takes the lock on the record's row before the write, so that the next one
  # waits, and finds the row this one links once it has committed. Inside a
  # caller's transaction an attach of any type takes it, before its claims.
  defp lock_record(%{action_type: :update} = changeset, context, attachment_name, types) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      with {:ok, %{attachment: %{type: type}}} <-
             Pipeline.resolve(changeset.resource, attachment_name),
           true <- type in types,
           {:error, error} <- Lock.record(changeset.data, Scope.from_change(changeset, context)) do
        Ash.Changeset.add_error(changeset, error)
      else
        _ -> changeset
      end
    end)
  end

  defp lock_record(changeset, _context, _attachment_name, _types), do: changeset

  # A changeset built outside the caller's transaction and run inside it
  # takes the branch that is not nested, whose first step then runs in that
  # transaction: it locks the record before its claims, as a nested attach
  defp lock_in_open_transaction(%{action_type: :update} = changeset, context) do
    with true <- Ash.DataLayer.in_transaction?(changeset.resource),
         {:error, error} <- Lock.record(changeset.data, Scope.from_change(changeset, context)) do
      Ash.Changeset.add_error(changeset, error)
    else
      _ -> changeset
    end
  end

  defp lock_in_open_transaction(changeset, _context), do: changeset

  # Refuses by adding an error to the changeset: a `before_transaction` hook
  # has to return one. A blob created before the failure is kept in the
  # context, for the compensation to find.
  defp prepare(changeset, context, key, attachment_name, input) do
    scope = Scope.from_change(changeset, context)

    with true <- changeset.valid?,
         {:ok, target} <- Pipeline.resolve(changeset.resource, attachment_name) do
      case prepare_input(input, target, scope, changeset) do
        {:ok, blob, origin, generated} ->
          put_state(changeset, key, %{
            blob: blob,
            target: target,
            origin: origin,
            generated: generated
          })

        {:error, reason, blob} ->
          changeset
          |> put_state(key, %{blob: blob, target: target, origin: :stored})
          |> Ash.Changeset.add_error(reason)

        {:error, reason} ->
          Ash.Changeset.add_error(changeset, input_error(reason, key))
      end
    else
      false ->
        changeset

      {:error, %AshStorage.Error.NotDeclared{} = error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  defp put_state(changeset, key, entry) do
    Ash.Changeset.put_context(
      changeset,
      @state,
      Map.put(changeset.context[@state] || %{}, key, entry)
    )
  end

  defp link(changeset, record, context, key, {blob_key, attachment_key}, nested?) do
    case changeset.context[@state][key] do
      %{blob: blob, target: target, origin: origin} = entry ->
        scope = Scope.from_change(changeset, context)
        generated = Map.get(entry, :generated, [])

        with {:ok, linked} <- link_blob(record, blob, target, scope, origin, key, generated),
             {:ok, linked} <- analyze_later(origin, linked, target, scope),
             {:ok, blob} <- start_background(origin, linked, target, scope) do
          {:ok,
           record
           |> Ash.Resource.put_metadata(blob_key, blob)
           |> Ash.Resource.put_metadata(attachment_key, linked.attachment)
           |> keep_marked(Enum.map(linked.marked, &{&1, target}), nested?)}
        end

      nil ->
        {:ok, record}
    end
  end

  # A blob adopted from a signed id that was marked for purge after it was
  # confirmed is refused as the id would have been refused a moment earlier
  defp link_blob(record, blob, target, scope, origin, key, generated) do
    case Pipeline.link(record, blob, target, scope, generated) do
      {:error, :blob_not_found} when origin in [:adopted, :linked] ->
        {:error, input_error(:invalid_signed_blob_id, key)}

      {:error, :blob_not_found} ->
        {:error, Ash.Error.Query.NotFound.exception(resource: target.blob_resource)}

      other ->
        other
    end
  end

  # A signed blob id that cannot be used is an error in the argument it came
  # from. One message covers everything up to reading the blob, so that the
  # error does not tell which blobs exist or what an id was signed for; an
  # expired id is told apart, so that the client knows to ask for a new one.
  defp input_error(:invalid_signed_blob_id, {_attachment, argument}),
    do: invalid_argument(argument, "is not a valid signed blob id")

  defp input_error(:expired_signed_blob_id, {_attachment, argument}),
    do: invalid_argument(argument, "is an expired signed blob id")

  defp input_error({:upload_rule, _rule, _vars} = broken, {_attachment, argument}),
    do: Rules.error(broken, argument)

  defp input_error({:upload_mismatch, vars}, {_attachment, argument}) do
    Ash.Error.Changes.InvalidArgument.exception(
      field: argument,
      message: "does not match the upload that was prepared",
      vars: vars
    )
  end

  defp input_error(reason, _key), do: reason

  defp invalid_argument(argument, message),
    do: Ash.Error.Changes.InvalidArgument.exception(field: argument, message: message)

  # A file with a path is held to the rules by its size on disk before it is
  # read, so that a file over the limit is never read; every file is held to
  # them again once it is read
  defp prepare_input({:upload, io, source_opts}, target, scope, changeset) do
    with :ok <- Rules.check(target.attachment, %{byte_size: Source.size_on_disk(io)}),
         source = Source.new(io, source_opts),
         :ok <-
           Rules.check(target.attachment, %{
             byte_size: source.byte_size,
             content_type: source.content_type
           }),
         {:ok, blob, :stored} <- Pipeline.store(source, target, scope, changeset) do
      with {:ok, blob} <- Pipeline.analyze(blob, source, target, scope),
           {:ok, generated} <- Pipeline.generate_eager(blob, target, scope) do
        {:ok, blob, :stored, generated}
      else
        {:error, reason} -> {:error, reason, blob}
      end
    end
  end

  defp prepare_input({:blob, signed_id}, target, scope, changeset) do
    record = if changeset.action_type == :create, do: nil, else: changeset.data

    case Pipeline.adopt(signed_id, target, scope, record) do
      {:ok, blob, :linked} ->
        {:ok, blob, :linked, []}

      {:ok, blob, :adopted} ->
        with {:ok, blob} <- Pipeline.analyze(blob, :remote, target, scope),
             {:ok, generated} <- Pipeline.generate_eager(blob, target, scope) do
          {:ok, blob, :adopted, generated}
        end

      {:error, _} = error ->
        error
    end
  end

  # Once the action has failed: a blob this attach uploaded is purged, a blob
  # adopted from a direct upload is left as it is. A transaction that is
  # still open (the changeset was built outside it) decides about the rows,
  # so only the files are deleted.
  defp compensate_after_transaction(changeset, context, key) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:error, _} = error ->
        with %{blob: blob, target: target, origin: :stored} <- changeset.context[@state][key] do
          scope = Scope.from_change(changeset, context)

          if Ash.DataLayer.in_transaction?(changeset.resource),
            do: Purge.discard_files(blob, scope, target),
            else: Purge.discard(blob, scope, target)
        end

        error

      _changeset, result ->
        result
    end)
  end

  # Nested, the failure rolls the transaction back and no hook runs after
  # it: the failing hook deletes the files of every blob the action's
  # attaches uploaded
  defp discard_files_unless_valid(%{valid?: true} = changeset, _context), do: changeset

  defp discard_files_unless_valid(changeset, context) do
    discard_files(changeset, context)
    changeset
  end

  defp discard_files(changeset, context) do
    scope = Scope.from_change(changeset, context)

    for {_key, %{blob: blob, target: target, origin: :stored}} <- changeset.context[@state] || %{} do
      Purge.discard_files(blob, scope, target)
    end
  end

  # The background analyzers are recorded with the attachment row, in its
  # transaction. A blob this record already had recorded them when it came.
  defp analyze_later(:linked, linked, _target, _scope), do: {:ok, linked}

  defp analyze_later(_origin, %{blob: blob} = linked, target, scope) do
    with {:ok, blob} <- Pipeline.analyze_later(blob, target, scope) do
      {:ok, %{linked | blob: blob}}
    end
  end

  # A blob this record already had started its background work when it
  # came. On a create the record is unknown before the write, as on an
  # upsert, so only `link/5` can tell that the row was there already.
  defp start_background(:linked, %{blob: blob}, _target, _scope), do: {:ok, blob}
  defp start_background(_origin, %{kept?: true, blob: blob}, _target, _scope), do: {:ok, blob}

  defp start_background(_origin, %{blob: blob}, target, scope),
    do: Pipeline.start_background(blob, target, scope)

  @doc """
  Whether the action runs inside a transaction someone else opened. Then
  `after_transaction` hooks run before that transaction commits anyway, and
  Ash warns about each of them, so an action whose own hooks are the last to
  run can delete files at the end of `after_action` instead. Call it from a
  `change/3` body.
  """
  @spec nested?(Ash.Changeset.t()) :: boolean()
  def nested?(changeset), do: Ash.DataLayer.in_transaction?(changeset.resource)

  @doc """
  Hands the blobs `marked` for purge, each with the target it was attached
  through, to `purge_after_transaction/2` on the record's metadata. When
  nested there is no such hook: the blobs are left to the `:purge_blob` job
  or to `AshStorage.Operations.purge_marked/2`.
  """
  @spec keep_marked(struct(), [{struct(), AshStorage.Pipeline.Target.t()}], boolean()) ::
          struct()
  def keep_marked(record, [], _nested?), do: record
  def keep_marked(record, _marked, true), do: record

  def keep_marked(record, marked, false) do
    metadata = Map.update(record.__metadata__, @marked, marked, &(&1 ++ marked))
    %{record | __metadata__: metadata}
  end

  @doc """
  Registers the hook that purges the blobs `keep_marked/3` handed over, once
  the action's transaction has ended, through the `:purge_blob` action, with
  the target each was attached through, so that its files are deleted with
  the host's live service options. A blob resource with an AshOban trigger
  named `:purge_blob` leaves them to its job, and nothing is purged while a
  transaction is open. A purge that fails is logged and leaves the blob
  `:purging`. Not registered when nested.
  """
  @spec purge_after_transaction(Ash.Changeset.t(), map()) :: Ash.Changeset.t()
  def purge_after_transaction(changeset, context) do
    if nested?(changeset) do
      changeset
    else
      Ash.Changeset.after_transaction(changeset, fn
        changeset, {:ok, record} ->
          {marked, metadata} = Map.pop(record.__metadata__, @marked, [])

          unless Ash.DataLayer.in_transaction?(changeset.resource) do
            purge(marked, Scope.from_change(changeset, context))
          end

          {:ok, %{record | __metadata__: metadata}}

        _changeset, result ->
          result
      end)
    end
  end

  defp purge(marked, scope) do
    marked
    |> Enum.reject(fn {blob, _target} -> Triggers.declared?(blob.__struct__, :purge_blob) end)
    |> Enum.group_by(fn {_blob, target} -> target end, fn {blob, _target} -> blob end)
    |> Enum.each(fn {target, blobs} -> Purge.execute(blobs, scope, target) end)
  end
end
