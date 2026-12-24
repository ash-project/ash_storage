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
  # 2. the download, the transform and the upload run with no lock held. The
  #    key ends in the extension of the source's type, which is the
  #    variant's in most cases; when the transform returns a type with
  #    another extension, the row's key is written again, under the lock on
  #    the row and only if it still carries the token, before the upload
  #    starts, so that the row names the file whenever there is one;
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
  # Who may take over a `:failed` row: an attach that declares the variant
  # and `AshStorage.Operations.ensure_variant/4`, at once, and a request to
  # the variant route once `variant_timeout` has passed since the failure;
  # never a job.
  #
  # `generate_or_wait/6` waits for a row another call holds by reading it
  # again, with no lock and no transaction open between the reads, until a
  # deadline on the monotonic clock.
  #
  # A call that ends without a result, by an exception, an exit or a throw,
  # marks its row as a failure does. A claimant that dies, such as the
  # process of a request whose client left, cannot: a watcher does. Without
  # it one visitor who leaves a page early would keep the variant from
  # everyone: its row would stay `:processing` until `variant_timeout`, 15
  # minutes by default, and each request for it would wait and get `503`.
  # The watcher is a process that monitors the claimant from before the
  # claim until the call returns, linked to neither. When the claimant dies
  # holding the claim, it puts the row back to `:pending` under the row's
  # lock, if the row still carries the claim's token, and deletes the object
  # under the claim's key; a claim taken over meanwhile is left alone. A
  # job's last attempt marks the row `:failed` instead, as a failure there
  # does, so that the scheduler does not take it up again. The watcher runs
  # in the claim's scope, as the claim did. Inside a transaction the caller
  # opened there is no watcher: the claim rolls back with the claimant. A
  # released row is `:pending`, open to the next call, and due to the
  # `:generate_variant` trigger where the blob resource has one, whose job
  # then generates it whatever the variant's mode. A release that fails is
  # logged, and the death of the node releases nothing; then the row waits
  # for `variant_timeout`, as before. A file that cannot be deleted is
  # logged too; the row is released all the same.

  require Ash.Query
  require Logger

  alias AshStorage.Pipeline.{BlobKey, Lock, Rows, Scope, State, Target}
  alias AshStorage.VariantDefinition

  @max_error_length 500

  # How often a call that waits for a row another call holds reads it again
  @poll_ms 250

  @typedoc """
  Who generates: `:attach` for the eager variants of an attach, `:ensure`
  for `AshStorage.Operations.ensure_variant/4`, `:request` for a request to
  the variant route of `AshStorage.Plug.Blobs`, `:job` for a background job
  and `:last_job` for its last attempt. On a failure the row of `:job` goes
  back to `:pending`, for the job's next attempt; that of the others
  becomes `:failed`.
  """
  @type mode :: :attach | :ensure | :request | :job | :last_job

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
  - `{:transform_failed, text}` - the transform returned an error, or a
    result that is refused; `text` is what the row keeps, at most
    #{@max_error_length} characters;
  - what the download or the upload returned.

  After the last two the row is `:failed` (`:pending` for a job).

  An exception, exit or throw marks the row in the same way and is raised
  again.
  """
  @spec generate(struct(), VariantDefinition.t(), Target.t(), Scope.t(), mode()) ::
          {:ok, struct()} | {:error, term()}
  def generate(source_blob, variant_def, %Target{} = target, %Scope{} = scope, mode) do
    {module, _opts} = VariantDefinition.normalize(variant_def)
    content_type = source_blob.content_type || "application/octet-stream"

    cond do
      not is_nil(Map.get(source_blob, :variant_of_blob_id)) ->
        {:error, :variant_source}

      # a content type the caller may not read is not accepted
      not is_binary(content_type) or not module.accept?(content_type) ->
        {:error, :not_accepted}

      true ->
        digest = VariantDefinition.digest(variant_def)

        case existing(source_blob, variant_def.name, digest, scope) do
          {:ok, %{} = variant} when variant.variant_status in [:ready, nil] ->
            {:ok, variant}

          # held by a call that is still within its time: no claim, which
          # would lock the source's row and the variant's only to be refused
          {:ok, %{variant_status: :processing} = held} ->
            if expired?(held),
              do: claim_and_generate(source_blob, variant_def, target, scope, mode),
              else: {:error, :not_claimable}

          {:ok, _none_or_unready} ->
            claim_and_generate(source_blob, variant_def, target, scope, mode)

          {:error, _} = error ->
            error
        end
    end
  end

  @doc """
  As `generate/5`, and waits for a row another call holds: reads it again
  every 250 ms, with no lock and no transaction open, for at most `wait_ms`
  milliseconds on the monotonic clock. A row that becomes ready is
  returned; one that becomes open to this call, or disappears, is claimed
  and generated as `generate/5` does, within the same bound.

  Returns what `generate/5` returns, except that a row still held at the
  end is `{:error, :variant_in_progress}`, a `:failed` row not open to
  `mode` is `{:error, :failed}`, and a `:not_applicable` row is
  `{:error, :not_applicable}`.
  """
  @spec generate_or_wait(
          struct(),
          VariantDefinition.t(),
          Target.t(),
          Scope.t(),
          mode(),
          non_neg_integer()
        ) :: {:ok, struct()} | {:error, term()}
  def generate_or_wait(
        source_blob,
        variant_def,
        %Target{} = target,
        %Scope{} = scope,
        mode,
        wait_ms
      )
      when is_integer(wait_ms) and wait_ms >= 0 do
    deadline = System.monotonic_time(:millisecond) + wait_ms
    generate_until(source_blob, variant_def, target, scope, mode, deadline)
  end

  defp generate_until(source_blob, variant_def, target, scope, mode, deadline) do
    case generate(source_blob, variant_def, target, scope, mode) do
      {:error, reason} when reason in [:not_claimable, :claim_lost] ->
        wait(source_blob, variant_def, target, scope, mode, deadline)

      result ->
        result
    end
  end

  defp wait(source_blob, variant_def, target, scope, mode, deadline) do
    digest = VariantDefinition.digest(variant_def)

    case existing(source_blob, variant_def.name, digest, scope) do
      {:ok, %{variant_status: status} = row} when status in [:ready, nil] ->
        {:ok, row}

      {:ok, %{variant_status: :not_applicable}} ->
        {:error, :not_applicable}

      {:ok, %{variant_status: :failed} = row} ->
        if claimable?(row, mode),
          do: retry(source_blob, variant_def, target, scope, mode, deadline),
          else: {:error, :failed}

      {:ok, row} ->
        if is_nil(row) or claimable?(row, mode),
          do: retry(source_blob, variant_def, target, scope, mode, deadline),
          else: sleep_and_wait(source_blob, variant_def, target, scope, mode, deadline)

      {:error, _} = error ->
        error
    end
  end

  # A row that turned open, or went, is claimed again while time is left
  defp retry(source_blob, variant_def, target, scope, mode, deadline) do
    if System.monotonic_time(:millisecond) < deadline,
      do: generate_until(source_blob, variant_def, target, scope, mode, deadline),
      else: {:error, :variant_in_progress}
  end

  defp sleep_and_wait(source_blob, variant_def, target, scope, mode, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left > 0 ->
        Process.sleep(min(@poll_ms, left))
        wait(source_blob, variant_def, target, scope, mode, deadline)

      _ ->
        {:error, :variant_in_progress}
    end
  end

  # A variant goes to the service of its source blob, whatever service the
  # attachment names now
  defp claim_and_generate(source_blob, variant_def, target, scope, mode) do
    with {:ok, {service_mod, ctx}} <-
           AshStorage.Pipeline.Service.for_blob(source_blob, scope, target) do
      token = new_token()
      watcher = watch(source_blob, variant_def, token, target, scope, mode)

      try do
        with {:ok, claimed, token} <-
               claim(source_blob, variant_def, token, {service_mod, ctx}, target, scope, mode) do
          produce(source_blob, variant_def, claimed, token, {service_mod, ctx}, scope, mode)
        end
      after
        unwatch(watcher)
      end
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

  ## Rows an attach keeps

  @doc """
  For an attach that links `source`, under the lock on the source's row,
  which the caller holds: puts the row of each of `variant_defs` that is
  marked for purge back to `:stored` (`:pending` for a variant not ready),
  under the lock on that row, taken after the source's. A prune marks the
  variants no declaration produces; this attach makes them current again.
  Returns the names of the variants that have no row.
  """
  @spec keep(struct(), [VariantDefinition.t()], Scope.t()) :: {:ok, [atom()]} | {:error, term()}
  def keep(source, variant_defs, %Scope{} = scope) do
    Enum.reduce_while(variant_defs, {:ok, []}, fn variant_def, {:ok, missing} ->
      digest = VariantDefinition.digest(variant_def)

      with {:ok, %{} = row} <- existing(source, variant_def.name, digest, scope),
           :ok <- unmark(row, scope) do
        {:cont, {:ok, missing}}
      else
        {:ok, nil} -> {:cont, {:ok, missing ++ [variant_def.name]}}
        :gone -> {:cont, {:ok, missing ++ [variant_def.name]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp unmark(%{state: :purging} = row, scope) do
    case Lock.blob(row, scope) do
      {:ok, %{state: :purging} = locked} ->
        state = if locked.variant_status in [:ready, nil], do: :stored, else: :pending

        case Rows.update_blob(
               locked,
               :update_blob,
               %{state: state},
               Scope.to_opts(scope, authorize?: false)
             ) do
          {:ok, _} -> :ok
          {:error, _} = error -> error
        end

      {:ok, _} ->
        :ok

      {:error, :blob_not_found} ->
        :gone

      {:error, _} = error ->
        error
    end
  end

  defp unmark(_row, _scope), do: :ok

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
        with {:ok, key} <- AshStorage.resolve_variant_key(source.key, source.content_type) do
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
  defp claim(source_blob, variant_def, token, service, target, scope, mode) do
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
    with {:ok, key} <- AshStorage.resolve_variant_key(source.key, source.content_type) do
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
    with {:ok, key} <- AshStorage.resolve_variant_key(source.key, source.content_type) do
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
  defp claimable?(%{variant_status: :failed}, mode) when mode in [:attach, :ensure], do: true

  defp claimable?(%{variant_status: :failed} = row, :request), do: expired?(row)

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

  ## The watcher

  # Started before the claim's transaction, so that it covers the claim's
  # commit and the generation
  defp watch(source_blob, variant_def, token, target, scope, mode) do
    if Ash.DataLayer.in_transaction?(source_blob.__struct__) do
      nil
    else
      claimant = self()
      callers = [claimant | Process.get(:"$callers", [])]

      spawn_monitor(fn ->
        Process.put(:"$callers", callers)
        ref = Process.monitor(claimant)

        receive do
          :stop ->
            :ok

          {:DOWN, ^ref, :process, ^claimant, reason} ->
            release(source_blob, variant_def, {token, mode, reason}, target, scope)
        end
      end)
    end
  end

  # Returns once the watcher is gone
  defp unwatch(nil), do: :ok

  defp unwatch({pid, ref}) do
    send(pid, :stop)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end
  end

  defp release(source_blob, variant_def, claim, target, scope) do
    digest = VariantDefinition.digest(variant_def)

    with {:ok, %{} = row} <- existing(source_blob, variant_def.name, digest, scope),
         {:ok, released} <- release_row(row, claim, scope) do
      delete_released(source_blob, variant_def, released, target, scope)
    else
      {:ok, nil} -> :ok
      :not_held -> :ok
      {:error, error} -> log_release(source_blob, variant_def, error)
    end
  rescue
    exception -> log_release(source_blob, variant_def, exception)
  catch
    kind, reason -> log_release(source_blob, variant_def, {kind, reason})
  end

  # `{:ok, row}` for a row put back to `:pending`, or marked `:failed` on a
  # job's last attempt as a failure there is, so that the scheduler does not
  # take it up again; `:not_held` for a row that is not this claim's any more
  defp release_row(row, {token, mode, reason}, scope) do
    State.update(row, scope, fn fresh ->
      if fresh.variant_status == :processing and holds?(fresh, token) do
        state = State.read(fresh)

        {status, state} =
          if mode == :last_job do
            {:failed, Map.put(state, "variant", %{"error" => error_text(died(reason))})}
          else
            {:pending, Map.delete(state, "variant")}
          end

        {:ok, %{variant_status: status, state: :pending, ash_storage: state}}
      else
        {:error, :not_held}
      end
    end)
    |> case do
      {:error, :not_held} -> :not_held
      {:error, :blob_not_found} -> :not_held
      result -> result
    end
  end

  defp died(reason), do: "the process that generated it exited: " <> inspect(reason)

  defp delete_released(source_blob, variant_def, released, target, scope) do
    with {:ok, {service_mod, ctx}} <-
           AshStorage.Pipeline.Service.for_blob(released, scope, target),
         :ok <- AshStorage.Pipeline.Purge.delete_file({service_mod, ctx, released.key}) do
      :ok
    else
      {:error, error} -> log_delete(source_blob, variant_def, released, error)
    end
  rescue
    exception -> log_delete(source_blob, variant_def, released, exception)
  catch
    kind, reason -> log_delete(source_blob, variant_def, released, {kind, reason})
  end

  defp log_delete(source_blob, variant_def, released, error) do
    Logger.error(
      "AshStorage released the claim on the variant #{inspect(variant_def.name)} " <>
        "of the blob #{inspect(BlobKey.value(source_blob))}, whose claimant died, and the " <>
        "row is #{inspect(released.variant_status)}, but could not delete the file under " <>
        "the claim's key #{inspect(released.key)}: " <> describe(error)
    )
  end

  defp log_release(source_blob, variant_def, error) do
    Logger.error(
      "AshStorage could not release the claim on the variant #{inspect(variant_def.name)} " <>
        "of the blob #{inspect(BlobKey.value(source_blob))}, whose claimant died; it is " <>
        "claimed again once variant_timeout has passed: " <> describe(error)
    )
  end

  ## Generating

  defp produce(_source_blob, _variant_def, variant, nil, _service, _scope, _mode),
    do: {:ok, variant}

  defp produce(source_blob, variant_def, claimed, token, {service_mod, ctx}, scope, mode) do
    {module, opts} = VariantDefinition.normalize(variant_def)

    result =
      with {:ok, source_data} <-
             AshStorage.Operations.download(source_blob, Scope.to_opts(scope)),
           {:ok, transform_result, variant_data} <-
             run_transform(module, opts, source_blob, source_data),
           content_type = Map.get(transform_result, :content_type, source_blob.content_type),
           {:ok, claimed} <- retype_key(claimed, token, content_type, scope),
           {:ok, stored, upload_ctx} <-
             upload(source_blob, claimed, transform_result, variant_data, service_mod, ctx) do
        {:ok, claimed, stored, upload_ctx}
      end

    case result do
      {:ok, claimed, stored, upload_ctx} ->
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
  catch
    # an exception, an exit (a call that timed out in the transform) or a
    # throw marks the row as any failure does, and goes on to the caller
    kind, reason ->
      failure =
        if kind == :error,
          do: Exception.normalize(kind, reason, __STACKTRACE__),
          else: Exception.format_banner(kind, reason, __STACKTRACE__)

      fail(claimed, token, failure, {service_mod, ctx}, scope, mode)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # The row with the key the file is uploaded under. Nothing is stored under
  # the old key, and no other claim has written the new one, which keeps the
  # name generated for this claim.
  defp retype_key(claimed, token, content_type, scope) do
    case AshStorage.retype_variant_key(claimed.key, content_type) do
      {:ok, key} when key == claimed.key -> {:ok, claimed}
      {:ok, key} -> write_key(claimed, token, key, scope)
      {:error, _} = error -> error
    end
  end

  defp write_key(claimed, token, key, scope) do
    claimed
    |> State.update(scope, fn fresh ->
      if fresh.variant_status == :processing and holds?(fresh, token),
        do: {:ok, %{key: key}},
        else: {:error, :claim_lost}
    end)
    |> case do
      {:error, :blob_not_found} -> {:error, :claim_lost}
      result -> result
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp run_transform(module, opts, source_blob, source_data) do
    AshStorage.Pipeline.Temp.with_directory(fn directory ->
      source_path = Path.join(directory, "source")
      dest_path = Path.join(directory, "result")
      File.write!(source_path, source_data)

      with {:ok, metadata} <-
             transformed(module.transform(source_path, dest_path, opts, source_info(source_blob))),
           {:ok, metadata} <- transformed(checked(module, metadata)) do
        variant_data = File.read!(dest_path)
        {:ok, metadata, variant_data}
      end
    end)
  end

  # The transform's failure, told apart from a service's by its mark: what
  # the transform returned as its error, or why its result was refused, as
  # the text the variant's row keeps
  defp transformed({:error, reason}), do: {:error, {:transform_failed, error_text(reason)}}
  defp transformed(result), do: result

  # What `transform/4` is told of the source
  defp source_info(source_blob) do
    Map.take(source_blob, [:filename, :content_type, :byte_size, :metadata, :analysis])
  end

  # What the transform returned for the variant's content type and filename,
  # where it returned them; `nil` is not returned. The content type is kept
  # as it is compared.
  defp checked(module, metadata) do
    with {:ok, metadata} <- checked_content_type(module, metadata) do
      checked_filename(module, metadata)
    end
  end

  defp checked_content_type(module, metadata) do
    case Map.get(metadata, :content_type) do
      nil ->
        {:ok, Map.delete(metadata, :content_type)}

      content_type ->
        case AshStorage.Pipeline.Rules.media_type(content_type) do
          {:ok, normalized} ->
            {:ok, Map.put(metadata, :content_type, normalized)}

          :error ->
            {:error,
             "the variant module #{inspect(module)} returned the content type " <>
               "#{inspect(content_type)}, which is not a media type written type/subtype"}
        end
    end
  end

  defp checked_filename(module, metadata) do
    case Map.get(metadata, :filename) do
      nil ->
        {:ok, Map.delete(metadata, :filename)}

      filename ->
        if filename?(filename) do
          {:ok, metadata}
        else
          {:error,
           "the variant module #{inspect(module)} returned the filename #{inspect(filename)}; " <>
             "a variant's filename is a non-empty string without /, \\ or control characters"}
        end
    end
  end

  defp filename?(filename) when is_binary(filename) do
    filename != "" and String.valid?(filename) and
      not String.contains?(filename, ["/", "\\"]) and
      not String.match?(filename, ~r/[\x00-\x1f\x7f]/u)
  end

  defp filename?(_filename), do: false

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

    # the call is for the variant's row, which has no state yet
    ctx = %{ctx | blob: claimed, state: nil}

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
  catch
    kind, reason ->
      service_mod.delete(key, ctx)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # An exception, exit or throw on the way to the row takes the upload with
  # it, as no later claim deletes the key of a row that is not `:processing`.
  # The row is then marked as any failure is, if it can still be written.
  defp finish_or_discard(claimed, token, stored, {service_mod, ctx} = service, scope) do
    finish(claimed, token, stored, service, scope)
  catch
    kind, reason ->
      service_mod.delete(claimed.key, ctx)
      :erlang.raise(kind, reason, __STACKTRACE__)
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

  defp error_text({:transform_failed, text}), do: text
  defp error_text(reason), do: reason |> describe() |> String.slice(0, @max_error_length)

  defp describe(exception) when is_exception(exception), do: Exception.message(exception)
  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)
end
