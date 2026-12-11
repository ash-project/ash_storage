defmodule AshStorage.VariantGenerator do
  @moduledoc false
  # Generates a variant of a source blob. The variant's row is the claim:
  #
  # 1. under the lock on the source blob's row, the call inserts the row as
  #    `:processing`, or takes over a row that is `:pending`, claimed longer
  #    ago than the blob resource's `variant_timeout`, or `:failed` and open
  #    to a retry from this kind of call. The claim writes a new token under
  #    `ash_storage["variant"]["claim"]`, and the key and service the call
  #    will write to; a takeover gets a new key, so two calls never write
  #    one object. Once the takeover is committed, the file a `:processing`
  #    claimant may have written is deleted; inside a transaction the caller
  #    opened it is left in the service, with no row naming it;
  # 2. the download, the transform and the upload run with no lock held;
  # 3. under the lock on the variant's row, the call writes the file's
  #    attributes and `:ready` if the row still carries its token. A row that
  #    was taken over or purged meanwhile is not the call's any more: its
  #    upload is deleted and it reports `:claim_lost`.
  #
  # The source's lock comes first because the insert of a row that references
  # the source takes a share lock on it: two transactions that inserted and
  # then locked the source would deadlock. Nothing locks the source after the
  # claim. The claim and the end are short transactions of their own, or part
  # of the caller's; a refused claim comes back as a value and rolls nothing
  # back.
  #
  # Who may take over a `:failed` row: an attach that declares the variant,
  # and a read once `variant_timeout` has passed since the failure; never a
  # job.

  require Ash.Query

  alias AshStorage.Pipeline.{BlobKey, Lock, Rows, Scope, State, Target}
  alias AshStorage.Service.Context
  alias AshStorage.VariantDefinition

  @max_error_length 500

  @typedoc """
  Who generates: `:attach` for the eager variants of an attach, `:read` for
  a URL calculation, `:job` for a background job and `:last_job` for its
  last attempt. On a failure the row of `:job` goes back to `:pending`, for
  the job's next attempt; that of the others becomes `:failed`.
  """
  @type mode :: :attach | :read | :job | :last_job

  @doc """
  Returns the ready variant of `source_blob` that `variant_def` declares,
  generating it if no call has.

  Returns `{:ok, variant_blob}`, or `{:error, reason}` with:

  - `:not_accepted` - the variant does not accept the source's content type;
    no row is written;
  - `:variant_source` - the source is itself a variant;
  - `:not_claimable` - another call holds the claim, or the row is `:failed`
    and not open to this call, or `:not_applicable`;
  - `:claim_lost` - another call took the claim over while this one
    generated, or the row was purged;
  - what the download, the transform or the upload returned, after which the
    row is `:failed` (`:pending` for a job).
  """
  @spec generate(struct(), VariantDefinition.t(), Target.t(), Scope.t(), mode()) ::
          {:ok, struct()} | {:error, term()}
  def generate(source_blob, variant_def, %Target{} = target, %Scope{} = scope, mode \\ :read) do
    {module, _opts} = VariantDefinition.normalize(variant_def)
    content_type = source_blob.content_type || "application/octet-stream"

    cond do
      not is_nil(Map.get(source_blob, :variant_of_blob_id)) ->
        {:error, :variant_source}

      not module.accept?(content_type) ->
        {:error, :not_accepted}

      true ->
        digest = VariantDefinition.digest(variant_def)

        case existing(source_blob, variant_def.name, digest, scope) do
          {:ok, %{} = variant} when variant.variant_status in [:ready, nil] ->
            {:ok, variant}

          {:ok, _none_or_unready} ->
            claim_and_generate(source_blob, variant_def, target, scope, mode)

          {:error, _} = error ->
            error
        end
    end
  end

  # A variant goes to the service of its source blob, whatever service the
  # attachment names now
  defp claim_and_generate(source_blob, variant_def, target, scope, mode) do
    with {:ok, {service_mod, ctx}} <-
           AshStorage.Pipeline.Service.for_blob(source_blob, scope, target),
         {:ok, claimed, token} <-
           claim(source_blob, variant_def, {service_mod, ctx}, target, scope, mode) do
      produce(source_blob, variant_def, claimed, token, {service_mod, ctx}, scope, mode)
    end
  end

  # The variant by the blob resource's `:unique_variant` identity, whatever
  # its status and whatever the caller may read
  defp existing(source_blob, variant_name, digest, scope) do
    name = to_string(variant_name)
    source_id = BlobKey.value(source_blob)

    source_blob.__struct__
    |> Ash.Query.filter(
      variant_of_blob_id == ^source_id and variant_name == ^name and
        variant_digest == ^digest
    )
    |> Ash.Query.limit(1)
    |> Ash.read(Scope.to_opts(scope, action: :read_blobs, authorize?: false))
    |> case do
      {:ok, [variant]} -> {:ok, variant}
      {:ok, []} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  ## Pending rows

  @doc """
  Writes a `:pending` row for each of `variant_defs` that accepts the
  source's content type and has none, and puts a `:failed` one back to
  `:pending`: an attach that declares a variant asks for it again. Returns
  the rows it wrote, each of which needs a job.

  The caller holds the lock on the source's row, as the link step of an
  attach does, so no claim inserts a row of this source meanwhile.
  """
  @spec pend(struct(), [VariantDefinition.t()], Target.t(), Scope.t()) ::
          {:ok, [struct()]} | {:error, term()}
  def pend(source, variant_defs, %Target{} = target, %Scope{} = scope) do
    content_type = source.content_type || "application/octet-stream"

    with {:ok, service} <- AshStorage.Pipeline.Service.for_blob(source, scope, target) do
      variant_defs
      |> Enum.filter(fn variant_def ->
        {module, _opts} = VariantDefinition.normalize(variant_def)
        module.accept?(content_type)
      end)
      |> Enum.reduce_while({:ok, []}, fn variant_def, {:ok, pended} ->
        case pend_one(source, variant_def, service, scope) do
          {:ok, nil} -> {:cont, {:ok, pended}}
          {:ok, row} -> {:cont, {:ok, pended ++ [row]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp pend_one(source, variant_def, {_service_mod, ctx}, scope) do
    digest = VariantDefinition.digest(variant_def)

    case existing(source, variant_def.name, digest, scope) do
      {:ok, nil} ->
        with {:ok, key} <- AshStorage.resolve_variant_key(source.key) do
          attrs = %{
            key: key,
            filename: "#{variant_def.name}_#{source.filename}",
            content_type: source.content_type,
            service_name: AshStorage.Pipeline.Service.stored_name(ctx.service),
            variant_of_blob_id: BlobKey.value(source),
            variant_name: to_string(variant_def.name),
            variant_digest: digest
          }

          Rows.create_variant(source.__struct__, attrs, :pending, Scope.to_opts(scope))
        end

      {:ok, %{variant_status: :failed} = row} ->
        row
        |> State.update(scope, fn
          %{variant_status: :failed} = fresh ->
            {:ok,
             %{variant_status: :pending, ash_storage: Map.delete(State.read(fresh), "variant")}}

          _fresh ->
            :unchanged
        end)
        |> case do
          {:ok, %{variant_status: :pending} = row} -> {:ok, row}
          {:ok, _} -> {:ok, nil}
          {:error, _} = error -> error
        end

      {:ok, _row} ->
        {:ok, nil}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Ends a row that no call is generating, without generating it: `:failed`
  with `reason`, or `:not_applicable`. A row another call has claimed, or
  that is ready, is left as it is.
  """
  @spec settle(struct(), :failed | :not_applicable, String.t() | nil, Scope.t()) ::
          {:ok, struct()} | {:error, term()}
  def settle(row, status, reason, %Scope{} = scope) do
    State.update(row, scope, fn fresh ->
      if fresh.variant_status == :pending or
           (fresh.variant_status == :processing and expired?(fresh)) do
        state = State.read(fresh)

        state =
          if reason,
            do: Map.put(state, "variant", %{"error" => reason}),
            else: Map.delete(state, "variant")

        {:ok, %{variant_status: status, state: :pending, ash_storage: state}}
      else
        :unchanged
      end
    end)
  end

  ## The claim

  # `{:ok, row, token}` for a row this call now holds, `{:ok, row, nil}` for
  # one that turned out to be ready. The locked part answers `{:claimed, row,
  # previous}`, with the row as it was before a takeover, or `{:ready, row}`.
  defp claim(source_blob, variant_def, service, target, scope, mode) do
    token = new_token()

    result =
      source_blob.__struct__
      |> Ash.transact(fn ->
        {:done, locked_claim(source_blob, variant_def, token, service, target, scope, mode)}
      end)
      |> case do
        {:ok, {:done, result}} -> result
        {:error, _} = error -> error
      end

    case result do
      {:ready, variant} ->
        {:ok, variant, nil}

      {:claimed, variant, previous} ->
        discard_previous(previous, scope, target)
        {:ok, variant, token}

      {:error, _} = error ->
        error
    end
  end

  defp locked_claim(source_blob, variant_def, token, service, target, scope, mode) do
    digest = VariantDefinition.digest(variant_def)

    with {:ok, source} <- Lock.blob(source_blob, scope),
         {:ok, row} <- existing(source, variant_def.name, digest, scope) do
      case row do
        nil -> insert_claim(source, variant_def, digest, token, service, target, scope)
        row -> take_over(row, source, token, service, target, scope, mode)
      end
    end
  end

  defp insert_claim(source, variant_def, digest, token, {_service_mod, ctx}, _target, scope) do
    with {:ok, key} <- AshStorage.resolve_variant_key(source.key) do
      attrs = %{
        key: key,
        filename: "#{variant_def.name}_#{source.filename}",
        content_type: source.content_type,
        service_name: AshStorage.Pipeline.Service.stored_name(ctx.service),
        variant_of_blob_id: BlobKey.value(source),
        variant_name: to_string(variant_def.name),
        variant_digest: digest,
        ash_storage: claim_state(%{}, token)
      }

      case Rows.create_variant(source.__struct__, attrs, :processing, Scope.to_opts(scope)) do
        {:ok, variant} -> {:claimed, variant, nil}
        {:error, _} = error -> inserted_first(source, variant_def, digest, scope, error)
      end
    end
  end

  # Another call inserted the row first, where no lock kept it out (ETS,
  # Mnesia)
  defp inserted_first(source, variant_def, digest, scope, error) do
    case existing(source, variant_def.name, digest, scope) do
      {:ok, %{}} -> {:error, :not_claimable}
      _ -> error
    end
  end

  defp take_over(row, source, token, {_service_mod, ctx}, _target, scope, mode) do
    with {:ok, key} <- AshStorage.resolve_variant_key(source.key) do
      result =
        State.update(row, scope, fn fresh ->
          cond do
            fresh.variant_status in [:ready, nil] ->
              {:error, {:ready, fresh}}

            claimable?(fresh, mode) ->
              {:ok,
               %{
                 variant_status: :processing,
                 state: :pending,
                 key: key,
                 service_name: AshStorage.Pipeline.Service.stored_name(ctx.service),
                 ash_storage: claim_state(fresh.ash_storage, token)
               }}

            true ->
              {:error, :not_claimable}
          end
        end)

      case result do
        {:ok, variant} -> {:claimed, variant, row}
        {:error, {:ready, variant}} -> {:ready, variant}
        {:error, :blob_not_found} -> {:error, :not_claimable}
        {:error, _} = error -> error
      end
    end
  end

  defp claimable?(%{variant_status: :pending}, _mode), do: true
  defp claimable?(%{variant_status: :processing} = row, _mode), do: expired?(row)
  defp claimable?(%{variant_status: :failed}, :attach), do: true
  defp claimable?(%{variant_status: :failed} = row, :read), do: expired?(row)
  defp claimable?(_row, _mode), do: false

  # Whether `variant_timeout` has passed since the row was last written: the
  # claim, or the failure
  defp expired?(row) do
    timeout =
      row.__struct__
      |> AshStorage.BlobResource.Info.variant_timeout()
      |> AshStorage.BlobResource.Info.seconds()

    DateTime.diff(DateTime.utc_now(), as_datetime(row.updated_at), :second) >= timeout
  end

  defp as_datetime(%DateTime{} = datetime), do: datetime
  defp as_datetime(%NaiveDateTime{} = naive), do: DateTime.from_naive!(naive, "Etc/UTC")

  defp new_token, do: 16 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  defp claim_state(state, token),
    do: Map.put(State.read(state), "variant", %{"claim" => token})

  defp holds?(row, token), do: get_in(State.read(row), ["variant", "claim"]) == token

  # The file an earlier claimant may have written goes with its claim, once
  # the takeover is committed. Only a `:processing` claimant may have
  # written one: a `:pending` row never had a file, and a call that failed
  # deleted what it uploaded. Inside a transaction the caller opened, which
  # may still roll back to the earlier claim, the file is left in place.
  defp discard_previous(nil, _scope, _target), do: :ok

  defp discard_previous(%{variant_status: status}, _scope, _target) when status != :processing,
    do: :ok

  defp discard_previous(previous, scope, target) do
    if not Ash.DataLayer.in_transaction?(previous.__struct__) do
      with {:ok, {service_mod, ctx}} <-
             AshStorage.Pipeline.Service.for_blob(previous, scope, target) do
        AshStorage.Pipeline.Purge.delete_file({service_mod, ctx, previous.key})
      end
    end

    :ok
  end

  ## Generating

  defp produce(_source_blob, _variant_def, variant, nil, _service, _scope, _mode),
    do: {:ok, variant}

  defp produce(source_blob, variant_def, claimed, token, {service_mod, ctx}, scope, mode) do
    {module, opts} = VariantDefinition.normalize(variant_def)

    result =
      with {:ok, source_data} <-
             AshStorage.Operations.download(source_blob, Scope.to_opts(scope)),
           {:ok, transform_result, variant_data} <- run_transform(module, opts, source_data) do
        upload(source_blob, claimed, transform_result, variant_data, service_mod, ctx)
      end

    case result do
      {:ok, stored, upload_ctx} ->
        # a row that could not be written ready is marked as any failure is;
        # the upload is gone already
        case finish_or_discard(claimed, token, stored, {service_mod, upload_ctx}, scope) do
          {:error, reason} when reason != :claim_lost ->
            fail(claimed, token, reason, {service_mod, ctx}, scope, mode)

          result ->
            result
        end

      {:error, reason} ->
        fail(claimed, token, reason, {service_mod, ctx}, scope, mode)
    end
  rescue
    exception ->
      fail(claimed, token, exception, {service_mod, ctx}, scope, mode)
      reraise exception, __STACKTRACE__
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp run_transform(module, opts, source_data) do
    source_path =
      Path.join(System.tmp_dir!(), "ash_storage_variant_src_#{AshStorage.generate_key()}")

    dest_path =
      Path.join(System.tmp_dir!(), "ash_storage_variant_dst_#{AshStorage.generate_key()}")

    File.write!(source_path, source_data)

    try do
      case module.transform(source_path, dest_path, opts) do
        {:ok, metadata} ->
          variant_data = File.read!(dest_path)
          {:ok, metadata, variant_data}

        {:error, reason} ->
          {:error, reason}
      end
    after
      File.rm(source_path)
      File.rm(dest_path)
    end
  end

  # sobelow_skip ["Crypto.WeakHash"]
  defp upload(source_blob, claimed, transform_metadata, variant_data, service_mod, ctx) do
    content_type = Map.get(transform_metadata, :content_type, source_blob.content_type)

    filename =
      Map.get(transform_metadata, :filename, "#{claimed.variant_name}_#{source_blob.filename}")

    # the rest of what the transform returned
    analysis =
      case Map.drop(transform_metadata, [:content_type, :filename]) do
        extra when extra == %{} -> %{}
        extra -> %{"transform" => State.stringify_keys(extra)}
      end

    # Services that forward the content type and filename onto the object
    # (AshStorage.Service.S3 sets the Content-Type header) need them here
    # the call is for the variant's row, which has no state yet
    ctx =
      %{ctx | blob: claimed, state: nil}
      |> Context.put_expected_md5(Base.encode64(:crypto.hash(:md5, variant_data)))
      |> Context.put_blob_metadata(content_type: content_type, filename: filename)

    source =
      AshStorage.Service.Source.new(variant_data, content_type: content_type, filename: filename)

    # stored through the source's service, which decides whether it keeps one
    {:sha256, sha256} = source.checksum

    checksum =
      if AshStorage.Pipeline.logical_checksum?(service_mod, ctx),
        do: AshStorage.Checksum.tag(:sha256, sha256)

    case upload_file(service_mod, claimed.key, source, ctx) do
      {:ok, service_state} ->
        attrs = %{
          filename: filename,
          content_type: content_type,
          byte_size: byte_size(variant_data),
          checksum: checksum,
          analysis: analysis
        }

        # a delete of the new file gets the state the service keeps for it
        {:ok, {attrs, service_state}, %{ctx | state: service_state}}

      # a failed upload may have left part of the file
      {:error, _} = error ->
        service_mod.delete(claimed.key, ctx)
        error
    end
  end

  defp upload_file(service_mod, key, source, ctx) do
    AshStorage.Pipeline.Service.upload(service_mod, key, source, ctx)
  rescue
    exception ->
      service_mod.delete(key, ctx)
      reraise exception, __STACKTRACE__
  end

  # An exception on the way to the row takes the upload with it, as no later
  # claim deletes the key of a row that is not `:processing`. The row is then
  # marked as any failure is, if it can still be written.
  defp finish_or_discard(claimed, token, stored, {service_mod, ctx} = service, scope) do
    finish(claimed, token, stored, service, scope)
  rescue
    exception ->
      service_mod.delete(claimed.key, ctx)
      reraise exception, __STACKTRACE__
  end

  # The row is ready if this call still holds it, with the state the service
  # keeps for the variant's file
  defp finish(claimed, token, {attrs, service_state}, {service_mod, ctx}, scope) do
    result =
      State.update(claimed, scope, fn fresh ->
        if fresh.variant_status == :processing and holds?(fresh, token) do
          ash_storage =
            fresh |> State.read() |> Map.delete("variant") |> State.put_service(service_state)

          {:ok,
           Map.merge(attrs, %{variant_status: :ready, state: :stored, ash_storage: ash_storage})}
        else
          {:error, :claim_lost}
        end
      end)

    case result do
      {:ok, variant} ->
        {:ok, variant}

      {:error, reason} when reason in [:claim_lost, :blob_not_found] ->
        service_mod.delete(claimed.key, ctx)
        {:error, :claim_lost}

      {:error, _} = error ->
        service_mod.delete(claimed.key, ctx)
        error
    end
  end

  # Records the failure on a row this call still holds. What a failed upload
  # may have left is deleted where the upload failed.
  defp fail(claimed, token, reason, _service, scope, mode) do
    status = if mode == :job, do: :pending, else: :failed

    State.update(claimed, scope, fn fresh ->
      if fresh.variant_status == :processing and holds?(fresh, token) do
        {:ok,
         %{
           variant_status: status,
           state: :pending,
           ash_storage: Map.put(State.read(fresh), "variant", %{"error" => error_text(reason)})
         }}
      else
        :unchanged
      end
    end)

    {:error, reason}
  end

  defp error_text(reason), do: reason |> describe() |> String.slice(0, @max_error_length)

  defp describe(exception) when is_exception(exception), do: Exception.message(exception)
  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)
end
