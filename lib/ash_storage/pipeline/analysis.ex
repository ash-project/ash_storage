defmodule AshStorage.Pipeline.Analysis do
  @moduledoc false
  # Analyzers: the entries a blob's `analyzers` map holds for them, running
  # one analyzer on a local file, recording its outcome, and writing its
  # `write_attributes` back to the host record. The attach paths and the
  # background job all go through here.

  require Logger

  alias AshStorage.Pipeline.{BlobKey, Owner, Rows, Scope, Source, Target}

  @max_error_length 500

  @doc """
  Writes a `"pending"` entry for each analyzer of the target's attachment, and
  sets `pending_analyzers` when one of them runs in the background. A no-op
  for an attachment without analyzers.
  """
  @spec init(struct(), Target.t(), Scope.t(), struct()) :: {:ok, struct()} | {:error, term()}
  def init(blob, %Target{} = target, %Scope{} = scope, record) do
    case analyzers(target) do
      [] ->
        {:ok, blob}

      analyzers ->
        entries = Map.new(analyzers, &entry(&1, target, scope, record))

        params =
          if Enum.any?(analyzers, fn {_, analyze, _, _} -> analyze == :oban end),
            do: %{analyzers: entries, pending_analyzers: true},
            else: %{analyzers: entries}

        Rows.update_blob(blob, :update_blob, params, Scope.to_opts(scope))
    end
  end

  @doc """
  Runs the eager analyzers that accept the blob's content type on `source`,
  and returns the blob with their outcomes and the host attributes their
  `write_attributes` map to. With `:remote` the bytes are downloaded from the
  blob's service first, once, and only when such an analyzer exists.
  """
  @spec run_eager(struct(), Source.t() | :remote, Target.t(), Scope.t()) ::
          {:ok, struct(), map()} | {:error, term()}
  def run_eager(blob, source, %Target{} = target, %Scope{} = scope) do
    content_type = blob.content_type || "application/octet-stream"

    case Enum.filter(analyzers(target), fn {module, analyze, _, _} ->
           analyze != :oban && module.accept?(content_type)
         end) do
      [] ->
        {:ok, blob, %{}}

      eager ->
        with {:ok, source} <- fetch(source, blob, target, scope) do
          run_each(eager, blob, source, scope)
        end
    end
  end

  defp fetch(%Source{} = source, _blob, _target, _scope), do: {:ok, source}

  defp fetch(:remote, blob, target, scope) do
    ctx =
      blob
      |> Target.blob_context(scope, target)
      |> AshStorage.Service.Context.put_expected_md5(presence(blob.checksum))

    with {:ok, data} <- blob.service_name.download(blob.key, ctx) do
      {:ok, Source.new(data)}
    end
  end

  defp presence(value) when value in [nil, ""], do: nil
  defp presence(value), do: value

  defp run_each(eager, blob, source, scope) do
    Source.with_local_path(source, fn path ->
      Enum.reduce_while(eager, {:ok, blob, %{}}, fn {module, _, opts, write_attributes},
                                                    {:ok, blob, writes} ->
        outcome = execute(module, path, opts)

        case complete(blob, to_string(module), outcome, scope) do
          {:ok, blob} ->
            {:cont, {:ok, blob, Map.merge(writes, host_writes(outcome, write_attributes))}}

          {:error, _} = error ->
            {:halt, error}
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
  action: `{:ok, metadata}`, `{:error, reason}`, or `:skipped` for an
  analyzer that does not accept the blob's content type. A failure keeps its
  reason on the entry as text and logs a warning; it does not fail the
  attach or the job. `write_error` is the reason writing the result to the
  host record failed, kept as the entry's `"write_error"`; `nil` removes one
  an earlier run left.
  """
  @spec complete(
          struct(),
          String.t(),
          {:ok, map()} | {:error, term()} | :skipped,
          Scope.t(),
          String.t() | nil
        ) :: {:ok, struct()} | {:error, term()}
  def complete(blob, analyzer_key, outcome, %Scope{} = scope, write_error \\ nil) do
    params =
      case outcome do
        {:ok, result} ->
          %{status: "complete", metadata_to_merge: result, write_error: write_error}

        {:error, reason} ->
          Logger.warning(
            "AshStorage analyzer #{analyzer_key} failed on blob #{inspect(BlobKey.value(blob))}"
          )

          %{status: "error", metadata_to_merge: %{}, error: error_text(reason)}

        :skipped ->
          %{status: "skipped", metadata_to_merge: %{}}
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
  Runs one pending analyzer on a stored blob: downloads the file, records the
  outcome and writes the analyzer's `write_attributes` to the host record.
  This is what the background job does for each pending analyzer.
  """
  @spec run_pending(struct(), module(), keyword()) :: {:ok, struct()} | {:error, term()}
  def run_pending(blob, analyzer_module, opts) do
    analyzer_key = to_string(analyzer_module)

    case Map.fetch(blob.analyzers || %{}, analyzer_key) do
      {:ok, entry} ->
        scope = opts |> Scope.from_opts() |> Scope.put_new_tenant(entry["tenant"])

        if analyzer_module.accept?(blob.content_type || "application/octet-stream") do
          with {:ok, data} <- AshStorage.Operations.download(blob, opts) do
            outcome =
              Source.with_local_path(Source.new(data), fn path ->
                execute(analyzer_module, path, keyword_opts(entry["opts"] || %{}))
              end)

            write_error =
              with {:ok, result} <- outcome,
                   {:error, text} <- write_back(blob, analyzer_key, entry, result, scope) do
                text
              else
                _ -> nil
              end

            complete(blob, analyzer_key, outcome, scope, write_error)
          end
        else
          complete(blob, analyzer_key, :skipped, scope)
        end

      :error ->
        {:error, :analyzer_not_configured}
    end
  end

  @doc """
  Gives every entry that has `write_attributes` but no record to write them
  to the host record's write target. A create does not know the record's key
  before the action has run. A no-op when no entry is missing one.
  """
  @spec bind_write_target(struct(), Target.t(), struct(), Scope.t()) ::
          {:ok, struct()} | {:error, term()}
  def bind_write_target(blob, %Target{} = target, record, %Scope{} = scope) do
    analyzers = blob.analyzers || %{}

    unbound? = fn entry ->
      Map.has_key?(entry, "write_attributes") and
        get_in(entry, ["write_target", "id"]) in [nil, ""]
    end

    if Enum.any?(analyzers, fn {_key, entry} -> unbound?.(entry) end) do
      write_target = write_target(target, record, scope)

      analyzers =
        Map.new(analyzers, fn {key, entry} ->
          if unbound?.(entry),
            do: {key, Map.put(entry, "write_target", write_target)},
            else: {key, entry}
        end)

      Rows.update_blob(blob, :update_blob, %{analyzers: analyzers}, Scope.to_opts(scope))
    else
      {:ok, blob}
    end
  end

  defp analyzers(%Target{attachment: attachment}) do
    AshStorage.AttachmentDefinition.normalize_analyzers(attachment.analyzers || [])
  end

  defp entry({module, _analyze, opts, write_attributes}, target, scope, record) do
    entry =
      %{"status" => "pending", "opts" => Map.new(opts, fn {k, v} -> {to_string(k), v} end)}
      |> put_tenant(Scope.to_tenant(scope.tenant, target.blob_resource))

    entry =
      if write_attributes == [] do
        entry
      else
        entry
        |> Map.put(
          "write_attributes",
          Map.new(write_attributes, fn {k, v} -> {to_string(k), to_string(v)} end)
        )
        |> Map.put("write_target", write_target(target, record, scope))
      end

    {to_string(module), entry}
  end

  defp write_target(target, record, scope) do
    target
    |> Owner.write_target(record)
    |> put_tenant(Scope.to_tenant(scope.tenant, target.resource))
  end

  defp put_tenant(map, nil), do: map
  defp put_tenant(map, tenant), do: Map.put(map, "tenant", tenant)

  defp host_writes({:ok, result}, write_attributes) do
    Enum.reduce(write_attributes, %{}, fn {result_key, attribute}, acc ->
      case Map.fetch(result, to_string(result_key)) do
        {:ok, value} -> Map.put(acc, attribute, value)
        :error -> acc
      end
    end)
  end

  defp host_writes(_outcome, _write_attributes), do: %{}

  # sobelow_skip ["DOS.BinToAtom"]
  defp keyword_opts(opts), do: Enum.map(opts, fn {k, v} -> {String.to_existing_atom(k), v} end)

  # Writes the result to the host record through its generated
  # `:write_analyzer_attributes` action: `:ok`, `:skipped` when the record is
  # not found or the scope cannot read it, `{:error, text}` when the write
  # fails, its target cannot be resolved, or it raises. The last two log a
  # warning. It never raises, so the analysis is always recorded.
  defp write_back(blob, analyzer_key, entry, result, scope) do
    write_attributes = entry["write_attributes"] || %{}
    write_target = entry["write_target"]

    # Keyed by attribute name as stored; the action's change matches the names
    # against the attributes the analyzers declare
    attrs =
      Enum.reduce(write_attributes, %{}, fn {result_key, attr_name}, acc ->
        case Map.fetch(result, result_key) do
          {:ok, value} -> Map.put(acc, attr_name, value)
          :error -> acc
        end
      end)

    if write_target && map_size(attrs) > 0 do
      host = "#{log_text(write_target["resource"])} #{log_text(write_target["id"])}"

      case write_host(write_target, attrs, scope) do
        :ok ->
          :ok

        :not_found ->
          Logger.warning(
            "AshStorage analyzer #{analyzer_key} on blob #{inspect(BlobKey.value(blob))} did not write its " <>
              "result: host record #{host} not found or not readable"
          )

          :skipped

        {:error, error} ->
          Logger.warning(
            "AshStorage analyzer #{analyzer_key} on blob #{inspect(BlobKey.value(blob))} could not write its " <>
              "result to host record #{host}: " <> log_text(error)
          )

          {:error, error |> describe() |> error_text()}
      end
    else
      :ok
    end
  end

  defp write_host(write_target, attrs, scope) do
    # The host's tenant can differ from the blob's, so the one recorded for
    # the host wins over the job's
    opts = %{scope | tenant: write_target["tenant"] || scope.tenant} |> Scope.to_opts()

    with {:ok, resource} <- host_resource(write_target["resource"]),
         :ok <- write_action(resource),
         {:ok, record} <- get_host(resource, write_target["id"], opts),
         {:ok, _record} <-
           record
           |> Ash.Changeset.new()
           |> Ash.Changeset.set_context(%{
             private: %{AshStorage.Changes.WriteAnalyzerAttributes.context_key() => attrs}
           })
           |> Ash.Changeset.for_update(:write_analyzer_attributes, %{}, opts)
           |> Ash.update(opts) do
      :ok
    end
  rescue
    error -> {:error, error}
  end

  # The resource an entry names, which may have been renamed or removed since
  # sobelow_skip ["DOS.BinToAtom"]
  defp host_resource(name) when is_binary(name) do
    resource = String.to_existing_atom(name)

    if Code.ensure_loaded?(resource) and Ash.Resource.Info.resource?(resource),
      do: {:ok, resource},
      else: {:error, "#{name} is not an Ash resource"}
  rescue
    ArgumentError -> {:error, "#{name} is not an Ash resource"}
  end

  defp host_resource(name), do: {:error, "#{inspect(name)} is not an Ash resource"}

  # The messages of an error, without the stack traces and bread crumbs Ash
  # adds to them; the log line keeps those
  defp describe(error) when is_binary(error), do: error

  defp describe(%{errors: [_ | _] = errors}) do
    errors |> Enum.map(&describe/1) |> Enum.uniq() |> Enum.join("; ")
  end

  defp describe(error) when is_exception(error) do
    error
    |> Map.replace(:stacktrace, nil)
    |> Map.replace(:bread_crumbs, [])
    |> Exception.message()
    |> String.trim()
  end

  defp describe(error), do: inspect(error)

  defp log_text(error) when is_binary(error), do: error
  defp log_text(error) when is_exception(error), do: Exception.message(error)
  defp log_text(error), do: inspect(error)

  # An entry left from before the resource's analyzers stopped declaring
  # `write_attributes` names a host that no longer has the action
  defp write_action(resource) do
    if Ash.Resource.Info.action(resource, :write_analyzer_attributes, :update),
      do: :ok,
      else: {:error, "#{inspect(resource)} has no :write_analyzer_attributes action"}
  end

  defp get_host(resource, id, opts) do
    case Ash.get(resource, id, opts) do
      {:ok, record} ->
        {:ok, record}

      {:error, error} ->
        if Enum.any?(
             List.wrap(Map.get(error, :errors, error)),
             &match?(%Ash.Error.Query.NotFound{}, &1)
           ),
           do: :not_found,
           else: {:error, error}
    end
  end
end
