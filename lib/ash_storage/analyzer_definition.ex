defmodule AshStorage.AnalyzerDefinition do
  @moduledoc "Represents a configured analyzer on an attachment"
  defstruct [
    :module,
    :opts,
    :analyze,
    :__spark_metadata__
  ]

  @schema [
    module: [
      type: {:or, [:atom, {:tuple, [:atom, :keyword_list]}]},
      doc:
        "The analyzer module (implementing `AshStorage.Analyzer`), or a `{module, opts}` tuple where opts are passed to `analyze/2`.",
      required: true
    ],
    analyze: [
      type: {:one_of, [:eager, :oban]},
      doc:
        "When to run this analyzer. `:eager` runs synchronously during attach, `:oban` runs in the background via AshOban.",
      default: :eager
    ]
  ]

  def schema, do: @schema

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
