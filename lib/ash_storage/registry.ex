defmodule AshStorage.Registry do
  @moduledoc false
  # How a blob resource finds its attachment resources. Each attachment
  # resource defines a marker module, `AshStorage.Registry.Attachments.<Resource>`,
  # that names it and its blob resource. Nothing is listed on the blob resource
  # and no domain is consulted: the markers are found among the modules loaded
  # in the VM and the `.beam` files on the code path.
  #
  # The loaded modules are read on every call. The code path is read on the
  # first call and, where the VM loads code on demand, again when the last read
  # is more than a second old. A release loads every marker at boot, so it
  # reads the code path once.

  @namespace AshStorage.Registry.Attachments
  @prefix Atom.to_string(@namespace) <> "."
  @state {__MODULE__, :on_disk}
  @clock {__MODULE__, :clock}
  @interval_ms 1_000

  @doc "The marker module of `attachment_resource`."
  # sobelow_skip ["DOS.ModuleConcat"]
  def marker(attachment_resource), do: Module.concat(@namespace, attachment_resource)

  @doc """
  Code that defines the marker of `attachment_resource`, for the body of
  that resource, so that the marker belongs to the resource's source file.
  """
  def define(attachment_resource, blob_resource) do
    body =
      quote do
        @moduledoc false
        # A compiler that loads modules lazily (Elixir 1.19 and later) would
        # leave the marker on disk and unloaded after a recompile in a running
        # VM, which reads the code path only once a second
        @compile {:autoload, true}

        def attachment_resource, do: unquote(attachment_resource)
        def blob_resource, do: unquote(blob_resource)
      end

    quote do
      Module.create(
        unquote(marker(attachment_resource)),
        unquote(Macro.escape(body)),
        Macro.Env.location(__ENV__)
      )
    end
  end

  @doc """
  The attachment resources of `blob_resource`, sorted.

  `:now` (in milliseconds of monotonic time) and `:mode` (`:interactive` or
  `:embedded`) replace the clock and the code server's mode.
  """
  @spec attachment_resources(Ash.Resource.t(), keyword()) :: [Ash.Resource.t()]
  def attachment_resources(blob_resource, opts \\ []) do
    (loaded() ++ on_disk(opts))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn marker ->
      case attachment_resource(marker, blob_resource) do
        {:ok, resource} -> [resource]
        :error -> []
      end
    end)
  end

  @doc """
  Raises unless the marker of `attachment_resource` loads and names
  `blob_resource`. Loading it before a row is written through the resource
  makes the blob resource find the row.
  """
  @spec ensure!(Ash.Resource.t(), Ash.Resource.t()) :: :ok
  def ensure!(attachment_resource, blob_resource) do
    marker = marker(attachment_resource)

    cond do
      not (Code.ensure_loaded?(marker) and function_exported?(marker, :blob_resource, 0)) ->
        raise ArgumentError,
              "#{inspect(attachment_resource)} does not define the module #{inspect(marker)}, " <>
                "through which its blob resource finds its rows. Recompile " <>
                "#{inspect(attachment_resource)}."

      (named = marker.blob_resource()) != blob_resource ->
        raise ArgumentError,
              "#{inspect(attachment_resource)} belongs to the blob resource #{inspect(named)}, " <>
                "but was used with the blob resource #{inspect(blob_resource)}. A host's " <>
                "`blob_resource` has to be the one its `attachment_resource` names."

      true ->
        :ok
    end
  end

  # A marker counts when it loads and names `blob_resource`, and its attachment
  # resource still loads and names it too. A marker whose resource was deleted
  # or moved to another blob resource is left over and ignored.
  defp attachment_resource(marker, blob_resource) do
    with true <- names?(marker, :blob_resource, blob_resource),
         resource = marker.attachment_resource(),
         true <- attachment_resource_of?(resource, blob_resource) do
      {:ok, resource}
    else
      _ -> :error
    end
  end

  defp names?(marker, function, value) do
    Code.ensure_loaded?(marker) and function_exported?(marker, function, 0) and
      apply(marker, function, []) == value
  end

  defp attachment_resource_of?(resource, blob_resource) do
    Code.ensure_loaded?(resource) and Ash.Resource.Info.resource?(resource) and
      AshStorage.AttachmentResource in Spark.extensions(resource) and
      Spark.Dsl.Extension.get_opt(resource, [:attachment], :blob_resource) == blob_resource
  end

  defp loaded do
    for module <- :erlang.loaded(),
        String.starts_with?(Atom.to_string(module), @prefix),
        do: module
  end

  # The names on the code path, read again only when the VM loads code on
  # demand and the last read is more than a second old. One caller claims a
  # read; the others use the names there are.
  defp on_disk(opts) do
    now = Keyword.get_lazy(opts, :now, fn -> System.monotonic_time(:millisecond) end)
    clock = clock()

    case :persistent_term.get(@state, nil) do
      nil ->
        read(clock, :atomics.get(clock, 1), now)

      {mode, names} ->
        last = :atomics.get(clock, 1)

        if Keyword.get(opts, :mode, mode) == :interactive and now - last > @interval_ms,
          do: read(clock, last, now),
          else: names
    end
  end

  defp read(clock, last, now) do
    if :atomics.compare_exchange(clock, 1, last, now) == :ok do
      names = beam_names()
      state = {:code.get_mode(), names}
      if :persistent_term.get(@state, nil) != state, do: :persistent_term.put(@state, state)
      names
    else
      case :persistent_term.get(@state, nil) do
        {_mode, names} -> names
        nil -> beam_names()
      end
    end
  end

  # The atoms are names of `.beam` files under the namespace on the code path,
  # never user input
  # sobelow_skip ["DOS.StringToAtom"]
  defp beam_names do
    for dir <- :code.get_path(),
        {:ok, files} <- [:erl_prim_loader.list_dir(dir)],
        file <- files,
        file = List.to_string(file),
        String.starts_with?(file, @prefix),
        String.ends_with?(file, ".beam") do
      file |> String.trim_trailing(".beam") |> String.to_atom()
    end
  end

  defp clock do
    case :persistent_term.get(@clock, nil) do
      nil ->
        clock = :atomics.new(1, signed: true)
        :persistent_term.put(@clock, clock)
        clock

      clock ->
        clock
    end
  end
end
