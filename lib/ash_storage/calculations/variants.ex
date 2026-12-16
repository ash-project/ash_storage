defmodule AshStorage.Calculations.Variants do
  @moduledoc false
  # The URLs of one variant of many source blobs, for the variant URL
  # calculations. Where each points is decided as for the URL of the source
  # blob, at run time (`AshStorage.Pipeline.BlobUrl.destination/3`):
  #
  # - the application: the variant route's URL, signed without reading a
  #   variant row, or `nil` when the variant does not accept the source;
  # - the service: the service's URL of the variant's ready row of the
  #   current digest, or `nil` until there is one. The rows of every such
  #   source are loaded in one read, as the reader, through the `variants`
  #   relationship, whose filter decides what is ready.
  #
  # Nothing is generated, claimed or written. A source whose service cannot
  # be resolved, where it is asked, and a ready variant whose service gives
  # no URL, fail the calculation, as for the attachment's URL.

  alias AshStorage.Calculations.BlobUrl
  alias AshStorage.Pipeline.{Scope, Target}
  alias AshStorage.VariantDefinition

  @doc """
  The URL of the variant for each of `sources`, in their order; `nil` for a
  `nil` source. Inside `BlobUrl.values/1` only.
  """
  @spec urls!([struct() | nil], VariantDefinition.t(), Target.t(), map()) :: [String.t() | nil]
  def urls!(sources, variant_def, %Target{} = target, context) do
    scope = Scope.from_calculation(context)
    routes = Enum.map(sources, &route(&1, scope, target))

    ready =
      routes
      |> Enum.flat_map(fn
        {:service, source} -> [source]
        _ -> []
      end)
      |> ready_variants(variant_def, context)

    Enum.map(routes, fn
      nil -> nil
      {:app, source} -> app_url(source, variant_def, target, scope)
      {:service, source} -> service_url(Map.get(ready, source_key(source)), scope, target)
    end)
  end

  # The app's URL needs nothing but the declaration and the source; the
  # service's needs the variant's row, read below for all sources at once
  defp route(nil, _scope, _target), do: nil

  defp route(source, scope, target) do
    case AshStorage.Pipeline.BlobUrl.destination(source, scope, target) do
      {:ok, :app} ->
        {:app, source}

      {:ok, {:service, _service}} ->
        {:service, source}

      {:error, error} ->
        BlobUrl.fail!(error)
    end
  end

  defp app_url(source, variant_def, target, scope) do
    {module, _opts} = VariantDefinition.normalize(variant_def)
    content_type = source.content_type || "application/octet-stream"

    # a content type the reader may not read is not accepted
    if is_binary(content_type) and module.accept?(content_type) do
      case AshStorage.Pipeline.BlobUrl.variant_url(source, scope, target, variant_def) do
        {:ok, url} -> url
        {:error, error} -> BlobUrl.fail!(error)
      end
    end
  end

  defp service_url(nil, _scope, _target), do: nil
  defp service_url(variant, scope, target), do: BlobUrl.url!(variant, scope, target)

  # The ready variant of each source, by the source's key, in one read with
  # the reader's options
  defp ready_variants([], _variant_def, _context), do: %{}

  defp ready_variants(sources, variant_def, context) do
    name = to_string(variant_def.name)
    digest = VariantDefinition.digest(variant_def)

    case Ash.load(sources, :variants, reader_opts(context)) do
      {:ok, loaded} ->
        Map.new(loaded, fn source ->
          variant =
            Enum.find(source.variants, &(&1.variant_name == name and &1.variant_digest == digest))

          {source_key(source), variant}
        end)

      {:error, error} ->
        BlobUrl.fail!(error)
    end
  end

  defp source_key(source), do: AshStorage.Pipeline.BlobKey.value(source)

  # The reader's options, and the read's shared context, which Ash hands on
  # to the loads a calculation declares and not to this one
  defp reader_opts(context) do
    shared = context |> Map.get(:source_context, %{}) |> Map.get(:shared)

    [
      actor: Map.get(context, :actor),
      tenant: Map.get(context, :tenant),
      authorize?: Map.get(context, :authorize?),
      tracer: Map.get(context, :tracer),
      context: if(shared, do: %{shared: shared})
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end
end
