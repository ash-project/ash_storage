defmodule AshStorage.VariantDefinition do
  @moduledoc false
  # Represents a configured variant on an attachment
  defstruct [
    :name,
    :module,
    :generate,
    :version,
    :__spark_metadata__
  ]

  @schema [
    name: [
      type: :atom,
      doc: "Unique name for this variant (e.g. `:thumbnail`, `:hero`).",
      required: true
    ],
    module: [
      type: {:or, [:atom, {:tuple, [:atom, :keyword_list]}]},
      doc:
        "The variant module (implementing `AshStorage.Variant`), or a `{module, opts}` tuple where opts are passed to its `transform/3` or `transform/4`.",
      required: true
    ],
    generate: [
      type: {:one_of, [:on_demand, :eager, :oban]},
      doc:
        "When to generate this variant. `:on_demand` on the first request to its URL, which needs `serve_through :app`; `:eager` during attach; `:oban` in a background job.",
      default: :on_demand
    ],
    version: [
      type: {:or, [:integer, :string]},
      doc: """
      Part of the variant's digest, with its name and options. Change it to
      generate the variant again when the module changes what it makes from
      the same options. Absent by default.
      """
    ]
  ]

  @type t :: %__MODULE__{}

  def schema, do: @schema

  @doc """
  Normalize a VariantDefinition into a `{module, opts}` tuple.
  """
  def normalize(%__MODULE__{} = defn) do
    case defn.module do
      {module, opts} when is_atom(module) and is_list(opts) -> {module, opts}
      module when is_atom(module) -> {module, []}
    end
  end

  @doc """
  The digest that tells one definition of a variant from another:
  `"v1:"` and the first 16 hex digits of a SHA-256 over the variant's name,
  its options and its `version`. The module is not part of it.

  The options are encoded as data, in a fixed form that does not depend on
  the OTP release: their top-level keys are sorted, nested lists keep their
  order, and maps are sorted by key. Atoms, strings, integers, floats,
  tuples, lists and maps are data; anything else raises `ArgumentError`
  (`check_data/1` says so at compile time).
  """
  @spec digest(t()) :: String.t()
  def digest(%__MODULE__{} = defn) do
    {_module, opts} = normalize(defn)

    encoded =
      encode({to_string(defn.name), Enum.sort_by(opts, &encode(elem(&1, 0))), defn.version})

    "v1:" <> (:crypto.hash(:sha256, encoded) |> Base.encode16(case: :lower) |> binary_part(0, 16))
  end

  @doc """
  `:ok` when the definition's options and `version` are data the digest can
  encode, or `{:error, value}` with the first value that is not.
  """
  @spec check_data(t()) :: :ok | {:error, term()}
  def check_data(%__MODULE__{} = defn) do
    {_module, opts} = normalize(defn)

    case first_bad({opts, defn.version}) do
      nil -> :ok
      value -> {:error, value}
    end
  end

  defp first_bad(value) when is_struct(value), do: value
  defp first_bad(value) when is_tuple(value), do: value |> Tuple.to_list() |> first_bad()
  defp first_bad(value) when is_list(value), do: Enum.find_value(value, &first_bad/1)

  defp first_bad(value) when is_map(value),
    do: Enum.find_value(value, fn {k, v} -> first_bad(k) || first_bad(v) end)

  defp first_bad(value)
       when is_atom(value) or is_binary(value) or is_integer(value) or is_float(value),
       do: nil

  defp first_bad(value), do: value

  # Each value is tagged and its length given, so that no two values encode
  # alike
  defp encode(value) when is_atom(value), do: tagged("a", Atom.to_string(value))
  defp encode(value) when is_binary(value), do: tagged("b", value)
  defp encode(value) when is_integer(value), do: tagged("i", Integer.to_string(value))
  defp encode(value) when is_float(value), do: tagged("f", <<value::float-64>>)

  defp encode(value) when is_tuple(value),
    do: tagged("t", value |> Tuple.to_list() |> Enum.map_join(&encode/1))

  defp encode(value) when is_list(value), do: tagged("l", Enum.map_join(value, &encode/1))

  defp encode(value) when is_map(value) and not is_struct(value) do
    value
    |> Enum.map(fn {k, v} -> {encode(k), encode(v)} end)
    |> Enum.sort()
    |> Enum.map_join(fn {k, v} -> k <> v end)
    |> then(&tagged("m", &1))
  end

  defp encode(value), do: raise(ArgumentError, "not data: #{inspect(value)}")

  defp tagged(tag, body), do: tag <> Integer.to_string(byte_size(body)) <> ":" <> body
end
