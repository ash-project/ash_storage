defmodule AshStorage.Pipeline.Rules do
  @moduledoc false
  # The rules an attachment declares for the files it takes, checked on
  # every way a file reaches it. `check/2` takes the attachment and what is
  # known of the file, and returns `:ok` or the first rule the file breaks,
  # which `error/2` turns into the error of the argument the file came from.

  alias AshStorage.AttachmentDefinition

  @default_max_size {50, :megabyte}

  @units [byte: 1, kilobyte: 1_000, megabyte: 1_000_000, gigabyte: 1_000_000_000]

  # A media type, `type/subtype`, of the characters RFC 6838 allows in a name
  @media_type ~r{\A[a-z0-9][a-z0-9!#$&^_.+-]*/[a-z0-9][a-z0-9!#$&^_.+-]*\z}

  @typedoc "A rule a file breaks, with what the error reports."
  @type broken :: {:upload_rule, :max_size | :content_types, keyword()}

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
  A content type that is a media type, `type/subtype`, with or without
  parameters, as `normalize_type/1` writes it; `:error` for anything else.
  """
  @spec media_type(term()) :: {:ok, String.t()} | :error
  def media_type(content_type) when is_binary(content_type) do
    normalized = normalize_type(content_type)
    if Regex.match?(@media_type, normalized), do: {:ok, normalized}, else: :error
  end

  def media_type(_content_type), do: :error

  @doc """
  A content type as it is compared: trimmed, lower-cased, and without its
  parameters, so that `"Text/Plain; charset=utf-8"` is `"text/plain"`.
  """
  @spec normalize_type(String.t()) :: String.t()
  def normalize_type(content_type) do
    content_type
    |> String.split(";", parts: 2)
    |> hd()
    |> String.trim()
    |> String.downcase()
  end

  @doc """
  The attachment's `content_types` as declared: a list of media types, each
  `type/subtype`. Returns them normalized, or an error that names the first
  one that is not a media type.
  """
  @spec content_types(term()) :: {:ok, [String.t()]} | {:error, String.t()}
  def content_types([]),
    do:
      {:error,
       "content_types must list at least one media type, got: []; " <>
         "leave the option out to take any type"}

  def content_types(types) when is_list(types) do
    Enum.reduce_while(types, {:ok, []}, fn type, {:ok, acc} ->
      case content_type(type) do
        {:ok, type} -> {:cont, {:ok, acc ++ [type]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  def content_types(other),
    do: {:error, "content_types must be a list of media types, got: #{inspect(other)}"}

  defp content_type(type) when is_binary(type) do
    normalized = normalize_type(type)

    cond do
      String.contains?(normalized, "*") ->
        {:error,
         "content_types does not support wildcards, got: #{inspect(type)}; " <>
           "list each type, such as \"image/png\""}

      Regex.match?(@media_type, normalized) and normalized == String.downcase(String.trim(type)) ->
        {:ok, normalized}

      true ->
        {:error,
         "content_types must hold media types written type/subtype, without parameters, " <>
           "got: #{inspect(type)}"}
    end
  end

  defp content_type(other),
    do: {:error, "content_types must hold strings, got: #{inspect(other)}"}

  @doc """
  Checks what is known of a file against the attachment's rules, the size
  first. `facts` holds the `:byte_size` and the `:content_type`, each when
  it is known; a `:content_type` of `nil` is `application/octet-stream`.
  """
  @spec check(AttachmentDefinition.t(), map()) :: :ok | {:error, broken()}
  def check(%AttachmentDefinition{} = attachment, facts) do
    with :ok <- check_size(max_size(attachment), Map.get(facts, :byte_size)) do
      check_type(attachment.content_types, facts)
    end
  end

  # A type not yet known is not checked; a known file without one, such
  # as a row written without it, is `application/octet-stream`
  defp check_type(nil, _facts), do: :ok

  defp check_type(allowed, facts) do
    case Map.fetch(facts, :content_type) do
      :error -> :ok
      {:ok, nil} -> compare_type(allowed, "application/octet-stream")
      {:ok, content_type} -> compare_type(allowed, content_type)
    end
  end

  defp compare_type(allowed, content_type) do
    if normalize_type(content_type) in allowed,
      do: :ok,
      else:
        {:error,
         {:upload_rule, :content_types,
          [allowed: Enum.join(allowed, ", "), content_type: content_type]}}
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

  def error({:upload_rule, :content_types, vars}, field) do
    Ash.Error.Changes.InvalidArgument.exception(
      field: field,
      message: "must be one of the content types %{allowed}",
      vars: [rule: :content_types] ++ vars
    )
  end
end
