defmodule AshStorage.Pipeline.Analysis do
  @moduledoc false
  # Analyzers: the entries a blob's `analyzers` map holds for them, running
  # one analyzer on a local file, and recording its outcome. The attach paths
  # and the background job all go through here.
  #
  # An entry holds a status and, for a failure, its reason; nothing else. The
  # module and options an analyzer runs with come from its declaration, which
  # a job resolves through the blob's attachment rows (`Definitions`), so an
  # entry whose declaration is gone becomes `"stale"` instead of running code
  # that the application no longer declares.

  require Logger

  alias AshStorage.Pipeline.{BlobKey, Definitions, Lock, Rows, Scope, Source, Target}

  @max_error_length 500

  # Statuses an attach leaves as they are: the analyzer has run, or will
  @kept ["pending", "complete", "error", "skipped"]

  @doc """
  Adds a `"pending"` entry for each analyzer of the target's attachment that
  the blob has no entry for, or only a `"stale"` one: the eager analyzers
  with `:eager`, those that run in the background with `:background`, which
  also sets `pending_analyzers`. Entries the blob already has are left as
  they are, so a second attach of a blob does not run its analyzers again. A
  no-op when nothing changes.

  The background entries are written by the step that writes the attachment
  row, in the same transaction: a job that the flag starts must find the row
  through which it resolves the analyzer's declaration. The blob's row is
  read again under its lock first, so that entries a concurrent attach added
  are kept.
  """
  @spec init(struct(), Target.t(), :eager | :background, Scope.t()) ::
          {:ok, struct()} | {:error, term()}
  def init(blob, %Target{} = target, kind, %Scope{} = scope) when kind in [:eager, :background] do
    case Enum.filter(analyzers(target), fn {_, analyze, _} -> kind?(analyze, kind) end) do
      [] -> {:ok, blob}
      declared -> add_pending(blob, declared, kind, scope)
    end
  end

  defp kind?(analyze, :background), do: analyze == :oban
  defp kind?(analyze, :eager), do: analyze != :oban

  defp add_pending(blob, declared, :eager, scope), do: put_pending(blob, declared, :eager, scope)

  defp add_pending(blob, declared, :background, scope) do
    with {:ok, blob} <- Lock.blob(blob, scope) do
      put_pending(blob, declared, :background, scope)
    end
  end

  defp put_pending(blob, declared, kind, scope) do
    current = blob.analyzers || %{}

    added =
      Enum.reject(declared, fn {module, _, _} ->
        get_in(current, [to_string(module), "status"]) in @kept
      end)

    case added do
      [] ->
        {:ok, blob}

      added ->
        entries =
          Enum.reduce(added, current, fn {module, _, _}, entries ->
            Map.put(entries, to_string(module), %{"status" => "pending"})
          end)

        params =
          if kind == :background,
            do: %{analyzers: entries, pending_analyzers: true},
            else: %{analyzers: entries}

        Rows.update_blob(blob, :update_blob, params, Scope.to_opts(scope))
    end
  end

  @doc """
  Runs the eager analyzers whose entry on the blob is `"pending"` and that
  accept the blob's content type on `source`, and returns the blob with
  their outcomes. With `:remote` the bytes are downloaded from the blob's
  service first, once, and only when such an analyzer exists.
  """
  @spec run_eager(struct(), Source.t() | :remote, Target.t(), Scope.t()) ::
          {:ok, struct()} | {:error, term()}
  def run_eager(blob, source, %Target{} = target, %Scope{} = scope) do
    content_type = blob.content_type || "application/octet-stream"

    case Enum.filter(analyzers(target), fn {module, analyze, _} ->
           analyze != :oban && pending?(blob, module) && module.accept?(content_type)
         end) do
      [] ->
        {:ok, blob}

      eager ->
        with {:ok, source} <- fetch(source, blob, target, scope) do
          run_each(eager, blob, source, scope)
        end
    end
  end

  defp pending?(blob, module),
    do: get_in(blob.analyzers || %{}, [to_string(module), "status"]) == "pending"

  defp fetch(%Source{} = source, _blob, _target, _scope), do: {:ok, source}

  defp fetch(:remote, blob, target, scope) do
    with {:ok, data} <-
           AshStorage.Checksum.download(blob, Target.blob_context(blob, scope, target)) do
      {:ok, Source.new(data)}
    end
  end

  defp run_each(eager, blob, source, scope) do
    Source.with_local_path(source, fn path ->
      Enum.reduce_while(eager, {:ok, blob}, fn {module, _, opts}, {:ok, blob} ->
        case complete(blob, to_string(module), execute(module, path, opts), scope) do
          {:ok, blob} -> {:cont, {:ok, blob}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end)
  end

  @doc "Runs one analyzer on a local file."
  @spec execute(module(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def execute(module, path, opts) do
    case module.analyze(path, opts) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Records an analyzer's outcome on the blob through its `:complete_analysis`
  action: `{:ok, metadata}`, `{:error, reason}`, `:skipped` for an analyzer
  that does not accept the blob's content type, or `:stale` for an entry no
  declaration applies to any more. A failure keeps its reason on the entry as
  text and logs a warning; it does not fail the attach or the job.
  """
  @spec complete(
          struct(),
          String.t(),
          {:ok, map()} | {:error, term()} | :skipped | :stale,
          Scope.t()
        ) :: {:ok, struct()} | {:error, term()}
  def complete(blob, analyzer_key, outcome, %Scope{} = scope) do
    params =
      case outcome do
        {:ok, result} ->
          %{status: "complete", metadata_to_merge: result}

        {:error, reason} ->
          Logger.warning(
            "AshStorage analyzer #{analyzer_key} failed on blob #{inspect(BlobKey.value(blob))}"
          )

          %{status: "error", metadata_to_merge: %{}, error: error_text(reason)}

        :skipped ->
          %{status: "skipped", metadata_to_merge: %{}}

        :stale ->
          %{status: "stale", metadata_to_merge: %{}}
      end

    Ash.update(
      blob,
      Map.put(params, :analyzer_key, analyzer_key),
      Scope.to_opts(scope, action: :complete_analysis)
    )
  end

  defp error_text(reason) when is_binary(reason), do: String.slice(reason, 0, @max_error_length)
  defp error_text(reason), do: reason |> inspect() |> String.slice(0, @max_error_length)

  @doc """
  Runs every pending analyzer of a stored blob, as the background job does:
  each with the module and options its declaration has now. An entry that no
  declaration reachable from the blob's attachment rows has becomes
  `"stale"`.
  """
  @spec run_all_pending(struct(), keyword()) :: {:ok, struct()} | {:error, term()}
  def run_all_pending(blob, opts) do
    scope = job_scope(blob, opts)

    with {:ok, declared} <- declared(blob, scope) do
      blob.analyzers
      |> Kernel.||(%{})
      |> Enum.filter(fn {_key, entry} -> entry["status"] == "pending" end)
      |> Enum.reduce_while({:ok, blob}, fn {key, _entry}, {:ok, blob} ->
        case run_declared(blob, key, Map.get(declared, key), scope) do
          {:ok, blob} -> {:cont, {:ok, blob}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  @doc """
  Runs one analyzer of a stored blob, whatever its status: downloads the
  file and records the outcome. The module and options come from the
  analyzer's declaration; without one, the entry becomes `"stale"`.
  """
  @spec run_pending(struct(), module(), keyword()) :: {:ok, struct()} | {:error, term()}
  def run_pending(blob, analyzer_module, opts) do
    key = to_string(analyzer_module)
    scope = job_scope(blob, opts)

    if Map.has_key?(blob.analyzers || %{}, key) do
      with {:ok, declared} <- declared(blob, scope) do
        run_declared(blob, key, Map.get(declared, key), scope)
      end
    else
      {:error, :analyzer_not_configured}
    end
  end

  defp run_declared(blob, key, nil, scope), do: complete(blob, key, :stale, scope)

  defp run_declared(blob, key, {module, analyzer_opts}, scope) do
    if module.accept?(blob.content_type || "application/octet-stream") do
      with {:ok, data} <- AshStorage.Operations.download(blob, Scope.to_opts(scope)) do
        outcome =
          Source.with_local_path(Source.new(data), fn path ->
            execute(module, path, analyzer_opts)
          end)

        complete(blob, key, outcome, scope)
      end
    else
      complete(blob, key, :skipped, scope)
    end
  end

  # A job without a tenant, such as a scheduler's run over a blob resource
  # with `global? true` attribute multitenancy, runs in the tenant of the
  # blob's row, as AshOban's `use_tenant_from_record?` does
  defp job_scope(blob, opts) do
    opts |> Scope.from_opts() |> Scope.put_new_tenant(row_tenant(blob))
  end

  defp row_tenant(%resource{} = blob) do
    if Ash.Resource.Info.multitenancy_strategy(resource) == :attribute,
      do: Map.get(blob, Ash.Resource.Info.multitenancy_attribute(resource))
  end

  # The analyzers that the declarations reachable from the blob's attachment
  # rows have now, by entry key. When two declarations give one key
  # different options, the first one counts, and a warning says so.
  defp declared(blob, scope) do
    with {:ok, declarations} <- Definitions.for_blob(blob, scope) do
      analyzers =
        for {host, attachment} <- declarations,
            {module, _analyze, opts} <- analyzers(attachment) do
          {to_string(module), {module, opts}, {host, attachment.name}}
        end

      {:ok,
       Enum.reduce(analyzers, %{}, fn {key, definition, where}, acc ->
         case Map.fetch(acc, key) do
           :error ->
             Map.put(acc, key, definition)

           {:ok, ^definition} ->
             acc

           {:ok, _other} ->
             Logger.warning(
               "AshStorage analyzer #{key} on blob #{inspect(BlobKey.value(blob))} is declared " <>
                 "differently by #{inspect(where)}; the first declaration is used"
             )

             acc
         end
       end)}
    end
  end

  defp analyzers(%Target{attachment: attachment}), do: analyzers(attachment)

  defp analyzers(%AshStorage.AttachmentDefinition{} = attachment) do
    AshStorage.AttachmentDefinition.normalize_analyzers(attachment.analyzers || [])
  end
end
