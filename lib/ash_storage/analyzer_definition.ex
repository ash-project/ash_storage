defmodule AshStorage.AnalyzerDefinition do
  @moduledoc false
  # Represents a configured analyzer on an attachment
  defstruct [
    :name,
    :module,
    :opts,
    :analyze,
    :__spark_metadata__
  ]

  @module_type {:or, [:atom, {:tuple, [:atom, :keyword_list]}]}

  @schema [
    name: [
      type: @module_type,
      doc: """
      The analyzer's name, unique within the attachment: a lowercase atom such
      as `:dimensions`. Without a name, the only argument is the module, and
      the name is the module's last segment, underscored: `MyApp.FileInfo`
      gets `:file_info`.
      """,
      required: true
    ],
    module: [
      type: @module_type,
      doc:
        "The analyzer module (implementing `AshStorage.Analyzer`), or a `{module, opts}` tuple where opts are passed to `analyze/2`.",
      required: false
    ],
    analyze: [
      type: {:one_of, [:eager, :oban]},
      doc:
        "When to run this analyzer. `:eager` runs synchronously during attach, `:oban` runs in the background via AshOban.",
      default: :eager
    ]
  ]

  @name_format ~r/\A[a-z][a-z0-9_]*\z/

  def schema, do: @schema

  @doc false
  # The entity's transform: `analyzer MyApp.FileInfo` names the analyzer
  # after its module; `analyzer :info, MyApp.FileInfo` names it
  def transform(%__MODULE__{module: nil, name: module} = defn) do
    with {:ok, name} <- default_name(module) do
      {:ok, %{defn | module: module, name: name}}
    end
  end

  def transform(%__MODULE__{name: name} = defn) do
    if is_atom(name) and Regex.match?(@name_format, Atom.to_string(name)) do
      {:ok, defn}
    else
      {:error,
       "an analyzer's name must be a lowercase atom of letters, digits and underscores, " <>
         "such as `:dimensions`; got: #{inspect(name)}"}
    end
  end

  defp default_name({module, _opts}), do: default_name(module)

  # sobelow_skip ["DOS.StringToAtom"]
  defp default_name(module) when is_atom(module) do
    case Atom.to_string(module) do
      "Elixir." <> _ ->
        name = module |> Module.split() |> List.last() |> Macro.underscore()

        if Regex.match?(@name_format, name),
          do: {:ok, String.to_atom(name)},
          else:
            {:error,
             "the analyzer #{inspect(module)} needs a name: `analyzer :name, #{inspect(module)}`"}

      _ ->
        {:error,
         "the analyzer #{inspect(module)} needs a module: `analyzer #{inspect(module)}, MyApp.Analyzer`"}
    end
  end

  @doc """
  Normalize an AnalyzerDefinition into a `{module, analyze_mode, opts}` tuple.
  """
  def normalize(%__MODULE__{} = defn) do
    {mod, opts} =
      case defn.module do
        {module, opts} when is_atom(module) and is_list(opts) -> {module, opts}
        module when is_atom(module) -> {module, []}
      end

    {mod, defn.analyze, opts}
  end
end
