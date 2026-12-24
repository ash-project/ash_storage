defmodule AshStorage.Pipeline.Analysis do
  @moduledoc false
  # Analyzers: their entries on the blob, under `ash_storage["analyzers"]`
  # by name, running one analyzer on a local file, and recording its outcome.
  # The attach paths and the background job all go through here.
  #
  # An entry holds a status and, for a failure, its reason; nothing else. The
  # module and options an analyzer runs with come from its declaration, which
  # a job resolves through the blob's attachment rows (`Definitions`), so an
  # entry whose declaration is gone becomes `"stale"` instead of running code
  # that the application no longer declares.

  require Ash.Query
  require Logger

  alias AshStorage.Pipeline.{BlobKey, Definitions, Scope, Source, State, Target}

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
  through which it resolves the analyzer's declaration.
  """
  @spec init(struct(), Target.t(), :eager | :background, Scope.t()) ::
          {:ok, struct()} | {:error, term()}
  def init(blob, %Target{} = target, kind, %Scope{} = scope) when kind in [:eager, :background] do
    case Enum.filter(analyzers(target), fn {_, _, analyze, _} -> kind?(analyze, kind) end) do
      [] -> {:ok, blob}
      declared -> State.update(blob, scope, &add_pending(&1, declared, kind))
    end
  end

  defp kind?(analyze, :background), do: analyze == :oban
  defp kind?(analyze, :eager), do: analyze != :oban

  defp add_pending(blob, declared, kind) do
    state = State.read(blob)

    case Enum.reject(declared, fn {name, _, _, _} ->
           get_in(State.analyzer(state, name) || %{}, ["status"]) in @kept
         end) do
      [] ->
        :unchanged

      added ->
        state =
          Enum.reduce(added, state, fn {name, _, _, _}, state ->
            State.put_analyzer(state, name, %{"status" => "pending"})
          end)

        if kind == :background,
          do: {:ok, %{ash_storage: state, pending_analyzers: true}},
          else: {:ok, %{ash_storage: state}}
    end
  end

  @doc """
  Runs the eager analyzers whose entry on the blob is `"pending"` on
  `source`, and returns the blob with their outcomes. One that does not
  accept the blob's content type is recorded as `"skipped"` without running;
  when the content type cannot be read, none runs.
  With `:remote` the bytes are downloaded from the blob's service first,
  once, and only when an analyzer accepts them.
  """
  @spec run_eager(struct(), Source.t() | :remote, Target.t(), Scope.t()) ::
          {:ok, struct()} | {:error, term()}
  def run_eager(blob, source, %Target{} = target, %Scope{} = scope) do
    content_type = blob.content_type || "application/octet-stream"

    {accepted, refused} =
      target
      |> analyzers()
      |> Enum.filter(fn {name, _, analyze, _} -> analyze != :oban && pending?(blob, name) end)
      |> split_by_acceptance(content_type)

    with {:ok, blob} <- skip_each(refused, blob, scope) do
      case accepted do
        [] ->
          {:ok, blob}

        eager ->
          with {:ok, source} <- fetch(source, blob, target, scope) do
            run_each(eager, blob, source, scope)
          end
      end
    end
  end

  # A content type the caller may not read (a field policy) says nothing
  # about the file: those analyzers stay pending
  defp split_by_acceptance(pending, content_type) when is_binary(content_type),
    do: Enum.split_with(pending, fn {_, module, _, _} -> module.accept?(content_type) end)

  defp split_by_acceptance(_pending, _content_type), do: {[], []}

  defp skip_each(refused, blob, scope) do
    Enum.reduce_while(refused, {:ok, blob}, fn {name, _, _, _}, {:ok, blob} ->
      case complete(blob, name, :skipped, scope) do
        {:ok, blob} -> {:cont, {:ok, blob}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp pending?(blob, name), do: (State.analyzer(blob, name) || %{})["status"] == "pending"

  defp fetch(%Source{} = source, _blob, _target, _scope), do: {:ok, source}

  defp fetch(:remote, blob, target, scope) do
    with {:ok, service} <- AshStorage.Pipeline.Service.for_blob(blob, scope, target),
         {:ok, data} <- AshStorage.Checksum.download(blob, service) do
      {:ok, Source.new(data)}
    end
  end

  defp run_each(eager, blob, source, scope) do
    Source.with_local_path(source, fn path ->
      Enum.reduce_while(eager, {:ok, blob}, fn {name, module, _, opts}, {:ok, blob} ->
        case complete(blob, name, execute(module, path, opts), scope) do
          {:ok, blob} -> {:cont, {:ok, blob}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end)
  end

  @doc """
  Runs one analyzer on a local file. One that raises, or returns anything but
  `{:ok, map}` or `{:error, reason}`, has failed, with the exception's
  message or what it returned as the reason: a file an analyzer cannot
  read fails neither the attach nor the job. An exit or a throw does.
  """
  @spec execute(module(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def execute(module, path, opts) do
    case module.analyze(path, opts) do
      {:ok, result} when is_map(result) ->
        {:ok, result}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error,
         "#{inspect(module)}.analyze/2 returned #{inspect(other)}, which is neither " <>
           "{:ok, map} nor {:error, reason}"}
    end
  rescue
    exception -> {:error, Exception.message(exception)}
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
  def complete(blob, name, outcome, %Scope{} = scope) do
    params =
      case outcome do
        {:ok, result} ->
          %{status: "complete", result: result}

        {:error, reason} ->
          Logger.warning(
            "AshStorage analyzer #{name} failed on blob #{inspect(BlobKey.value(blob))}"
          )

          %{status: "error", error: error_text(reason)}

        :skipped ->
          %{status: "skipped"}

        :stale ->
          %{status: "stale"}
      end

    Ash.update(
      blob,
      Map.put(params, :analyzer, name),
      Scope.to_opts(scope, action: :complete_analysis)
    )
  end

  defp error_text(reason) when is_binary(reason), do: String.slice(reason, 0, @max_error_length)
  defp error_text(reason), do: reason |> inspect() |> String.slice(0, @max_error_length)

  @doc """
  Runs every pending analyzer of a stored blob, as the background job does:
  each with the module and options its declaration has now. An entry that no
  declaration reachable from the blob's attachment rows has becomes
  `"stale"`. A blob marked with `pending_analyzers` that has no pending
  entry loses the mark, so that the scheduler does not pick it up again.
  """
  @spec run_all_pending(struct(), keyword()) :: {:ok, struct()} | {:error, term()}
  def run_all_pending(blob, opts) do
    scope = job_scope(blob, opts)

    case Enum.filter(State.analyzers(blob), fn {_name, entry} -> entry["status"] == "pending" end) do
      [] ->
        State.update(blob, scope, &clear_mark/1)

      pending ->
        with {:ok, declared} <- declared(blob, scope) do
          Enum.reduce_while(pending, {:ok, blob}, fn {name, _entry}, {:ok, blob} ->
            case run_declared(blob, name, Map.get(declared, name), scope) do
              {:ok, blob} -> {:cont, {:ok, blob}}
              {:error, _} = error -> {:halt, error}
            end
          end)
        end
    end
  end

  # An attach that added a pending entry since the job read the blob keeps
  # its mark
  defp clear_mark(blob) do
    if blob.pending_analyzers and not State.pending_analyzers?(blob),
      do: {:ok, %{pending_analyzers: false}},
      else: :unchanged
  end

  @doc """
  Runs one analyzer of a stored blob, whatever its status: downloads the
  file and records the outcome. The module and options come from the
  analyzer's declaration; without one, the entry becomes `"stale"`.
  """
  @spec run_pending(struct(), atom() | String.t(), keyword()) ::
          {:ok, struct()} | {:error, term()}
  def run_pending(blob, name, opts) do
    name = to_string(name)
    scope = job_scope(blob, opts)

    # Whether the blob has the entry is the stored row's answer: the copy
    # given may predate the attach that added it
    with {:ok, blob} <- stored(blob, scope) do
      if State.analyzer(blob, name) do
        with {:ok, declared} <- declared(blob, scope) do
          run_declared(blob, name, Map.get(declared, name), scope)
        end
      else
        {:error,
         %AshStorage.Error.NotDeclared{resource: blob.__struct__, kind: :analyzer, name: name}}
      end
    end
  end

  defp stored(%resource{} = blob, scope) do
    filter = [{BlobKey.name(resource), BlobKey.value(blob)}]

    resource
    |> Ash.Query.filter(^filter)
    |> Ash.read_one(Scope.to_opts(scope, action: :read_blobs, authorize?: false))
    |> case do
      {:ok, nil} -> {:error, Ash.Error.Query.NotFound.exception(resource: resource)}
      other -> other
    end
  end

  defp run_declared(blob, name, nil, scope), do: complete(blob, name, :stale, scope)

  defp run_declared(blob, name, {module, analyzer_opts}, scope) do
    if module.accept?(blob.content_type || "application/octet-stream") do
      with {:ok, data} <- AshStorage.Operations.download(blob, Scope.to_opts(scope)) do
        outcome =
          Source.with_local_path(Source.new(data), fn path ->
            execute(module, path, analyzer_opts)
          end)

        complete(blob, name, outcome, scope)
      end
    else
      complete(blob, name, :skipped, scope)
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
  # rows have now, by name. When two declarations give one name a different
  # module or options, the first one counts, and a warning says so.
  defp declared(blob, scope) do
    with {:ok, declarations} <- Definitions.for_blob(blob, scope) do
      analyzers =
        for {host, attachment} <- declarations,
            {name, module, _analyze, opts} <- analyzers(attachment) do
          {name, {module, opts}, {host, attachment.name}}
        end

      {:ok,
       Enum.reduce(analyzers, %{}, fn {name, definition, where}, acc ->
         case Map.fetch(acc, name) do
           :error ->
             Map.put(acc, name, definition)

           {:ok, ^definition} ->
             acc

           {:ok, _other} ->
             Logger.warning(
               "AshStorage analyzer #{name} on blob #{inspect(BlobKey.value(blob))} is declared " <>
                 "differently by #{inspect(where)}; the first declaration is used"
             )

             acc
         end
       end)}
    end
  end

  defp analyzers(%Target{attachment: attachment}), do: analyzers(attachment)

  # `{name, module, analyze, opts}` of each analyzer of the attachment, the
  # name as text, as the entries hold it
  defp analyzers(%AshStorage.AttachmentDefinition{} = attachment) do
    Enum.map(attachment.analyzers || [], fn defn ->
      {module, analyze, opts} = AshStorage.AnalyzerDefinition.normalize(defn)
      {to_string(defn.name), module, analyze, opts}
    end)
  end
end
