defmodule AshStorage.Pipeline.Rules do
  @moduledoc false
  # The rules an attachment declares for the files it takes, checked on
  # every way a file reaches it. `check/2` takes the attachment and what is
  # known of the file, and returns `:ok` or the first rule the file breaks,
  # which `error/2` turns into the error of the argument the file came from.

  alias AshStorage.AttachmentDefinition

  @default_max_size {50, :megabyte}

  @units [byte: 1, kilobyte: 1_000, megabyte: 1_000_000, gigabyte: 1_000_000_000]

  @typedoc "A rule a file breaks, with what the error reports."
  @type broken :: {:upload_rule, :max_size, keyword()}

  @doc """
  A size limit as the attachment's `max_size` and the `:default_max_size`
  configuration write it: a positive integer of bytes, `{amount, unit}`, or
  `:infinity`. Returns the bytes, or `:infinity`.
  """
  @spec size(term()) :: {:ok, pos_integer() | :infinity} | :error
  def size(:infinity), do: {:ok, :infinity}
  def size(bytes) when is_integer(bytes) and bytes > 0, do: {:ok, bytes}

  def size({amount, unit}) when is_integer(amount) and amount > 0 and is_atom(unit) do
    case Keyword.fetch(@units, unit) do
      {:ok, factor} -> {:ok, amount * factor}
      :error -> :error
    end
  end

  def size(_value), do: :error

  @doc "The forms `size/1` takes, for messages."
  @spec size_forms() :: String.t()
  def size_forms do
    "a positive integer of bytes, {amount, unit} with a positive integer amount and the unit " <>
      ":byte, :kilobyte, :megabyte or :gigabyte, or :infinity"
  end

  @doc """
  The attachment's size limit in bytes, or `:infinity`: its `max_size`, else
  `config :ash_storage, default_max_size:`, read on each call, else 50 MB.
  """
  @spec max_size(AttachmentDefinition.t()) :: pos_integer() | :infinity
  def max_size(%AttachmentDefinition{max_size: nil}), do: default_max_size()
  def max_size(%AttachmentDefinition{max_size: max_size}), do: max_size

  defp default_max_size do
    value = Application.get_env(:ash_storage, :default_max_size, @default_max_size)

    case size(value) do
      {:ok, bytes} ->
        bytes

      :error ->
        raise ArgumentError,
              "config :ash_storage, default_max_size: #{inspect(value)} is not a size limit; " <>
                "it must be #{size_forms()}"
    end
  end

  @doc """
  Checks what is known of a file against the attachment's rules. `facts`
  holds the `:byte_size`, when it is known.
  """
  @spec check(AttachmentDefinition.t(), map()) :: :ok | {:error, broken()}
  def check(%AttachmentDefinition{} = attachment, facts) do
    check_size(max_size(attachment), Map.get(facts, :byte_size))
  end

  defp check_size(:infinity, _byte_size), do: :ok
  defp check_size(_max, nil), do: :ok
  defp check_size(max, byte_size) when byte_size <= max, do: :ok

  defp check_size(max, byte_size),
    do: {:error, {:upload_rule, :max_size, [max: max, byte_size: byte_size]}}

  @doc "The error for a broken rule, on the argument or option `field`."
  @spec error(broken(), atom()) :: Exception.t()
  def error({:upload_rule, :max_size, vars}, field) do
    Ash.Error.Changes.InvalidArgument.exception(
      field: field,
      message: "must be at most %{max} bytes",
      vars: [rule: :max_size] ++ vars
    )
  end
end
