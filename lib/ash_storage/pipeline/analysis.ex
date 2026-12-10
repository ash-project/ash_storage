defmodule AshStorage.Pipeline.Analysis do
  @moduledoc false
  # Analyzers: the entries a blob's `analyzers` map holds for them, running
  # one analyzer on a local file, and recording its outcome. The attach paths
  # and the background job all go through here.

  require Logger

  alias AshStorage.Pipeline.{BlobKey, Rows, Scope, Source, Target}

  @max_error_length 500

  @doc """
  Writes a `"pending"` entry for each analyzer of the target's attachment, and
  sets `pending_analyzers` when one of them runs in the background. A no-op
  for an attachment without analyzers.
  """
  @spec init(struct(), Target.t(), Scope.t()) :: {:ok, struct()} | {:error, term()}
  def init(blob, %Target{} = target, %Scope{} = scope) do
    case analyzers(target) do
      [] ->
        {:ok, blob}

      analyzers ->
        entries = Map.new(analyzers, &entry(&1, target, scope))

        params =
          if Enum.any?(analyzers, fn {_, analyze, _} -> analyze == :oban end),
            do: %{analyzers: entries, pending_analyzers: true},
            else: %{analyzers: entries}

        Rows.update_blob(blob, :update_blob, params, Scope.to_opts(scope))
    end
  end

  @doc """
  Runs the eager analyzers that accept the blob's content type on `source`,
  and returns the blob with their outcomes. With `:remote` the bytes are
  downloaded from the blob's service first, once, and only when such an
  analyzer exists.
  """
  @spec run_eager(struct(), Source.t() | :remote, Target.t(), Scope.t()) ::
          {:ok, struct()} | {:error, term()}
  def run_eager(blob, source, %Target{} = target, %Scope{} = scope) do
    content_type = blob.content_type || "application/octet-stream"

    case Enum.filter(analyzers(target), fn {module, analyze, _} ->
           analyze != :oban && module.accept?(content_type)
         end) do
      [] ->
        {:ok, blob}

      eager ->
        with {:ok, source} <- fetch(source, blob, target, scope) do
          run_each(eager, blob, source, scope)
        end
    end
  end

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
  action: `{:ok, metadata}`, `{:error, reason}`, or `:skipped` for an
  analyzer that does not accept the blob's content type. A failure keeps its
  reason on the entry as text and logs a warning; it does not fail the
  attach or the job.
  """
  @spec complete(struct(), String.t(), {:ok, map()} | {:error, term()} | :skipped, Scope.t()) ::
          {:ok, struct()} | {:error, term()}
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
  Runs one pending analyzer on a stored blob: downloads the file and records
  the outcome. This is what the background job does for each pending
  analyzer.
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

            complete(blob, analyzer_key, outcome, scope)
          end
        else
          complete(blob, analyzer_key, :skipped, scope)
        end

      :error ->
        {:error, :analyzer_not_configured}
    end
  end

  defp analyzers(%Target{attachment: attachment}) do
    AshStorage.AttachmentDefinition.normalize_analyzers(attachment.analyzers || [])
  end

  defp entry({module, _analyze, opts}, target, scope) do
    entry =
      %{"status" => "pending", "opts" => Map.new(opts, fn {k, v} -> {to_string(k), v} end)}
      |> put_tenant(Scope.to_tenant(scope.tenant, target.blob_resource))

    {to_string(module), entry}
  end

  defp put_tenant(map, nil), do: map
  defp put_tenant(map, tenant), do: Map.put(map, "tenant", tenant)

  # sobelow_skip ["DOS.BinToAtom"]
  defp keyword_opts(opts), do: Enum.map(opts, fn {k, v} -> {String.to_existing_atom(k), v} end)
end
