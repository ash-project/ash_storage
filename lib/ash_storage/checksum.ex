defmodule AshStorage.Checksum do
  @moduledoc false
  # A blob's `checksum` is its algorithm and its base64 value, written as
  # `"<algorithm>:<base64>"`, from a closed set of algorithms: `md5` and
  # `sha256`. A value without a tag was written before the tag existed and is
  # an MD5. The library stores the SHA-256 of a file it uploads, when the
  # service grants `:logical_checksum`; an MD5 comes from rows written before
  # and from the confirmation of a direct upload. Both are verified after a
  # download.

  alias AshStorage.Service.Context

  @type algorithm :: :md5 | :sha256
  @type t :: {algorithm(), String.t()}
  @type error :: AshStorage.Error.Invalid.t()

  @algorithms %{"md5" => :md5, "sha256" => :sha256}

  @doc """
  Reads a stored or declared checksum: `{:ok, {algorithm, base64}}`, `{:ok,
  nil}` for none (`nil` or `""`), or `{:error, %AshStorage.Error.Invalid{}}`
  with the reason `:unknown_checksum_algorithm` for a tag outside the set,
  `:malformed_checksum` for an empty digest or something that is not a
  string. The value is not in the error.
  """
  @spec parse(term()) :: {:ok, t() | nil} | {:error, error()}
  def parse(value) when value in [nil, ""], do: {:ok, nil}

  def parse(value) when is_binary(value) do
    case String.split(value, ":", parts: 2) do
      [bare] -> {:ok, {:md5, bare}}
      [tag, digest] when tag != "" and digest != "" -> algorithm(tag, digest, value)
      _ -> invalid(:malformed_checksum)
    end
  end

  def parse(_value), do: invalid(:malformed_checksum)

  defp algorithm(tag, digest, _value) do
    case Map.fetch(@algorithms, tag) do
      {:ok, algorithm} -> {:ok, {algorithm, digest}}
      :error -> invalid(:unknown_checksum_algorithm)
    end
  end

  defp invalid(reason), do: {:error, %AshStorage.Error.Invalid{reason: reason}}

  @doc "The stored form of `algorithm` and `base64`: `\"md5:...\"`."
  @spec tag(algorithm(), String.t()) :: String.t()
  def tag(algorithm, base64) when algorithm in [:md5, :sha256] and is_binary(base64),
    do: "#{algorithm}:#{base64}"

  @doc """
  Normalises a checksum to its stored form: a bare value becomes an MD5, an
  empty one `nil`. `{:ok, stored | nil}` or the error of `parse/1`.
  """
  @spec normalize(term()) :: {:ok, String.t() | nil} | {:error, error()}
  def normalize(value) do
    case parse(value) do
      {:ok, nil} -> {:ok, nil}
      {:ok, {algorithm, base64}} -> {:ok, tag(algorithm, base64)}
      error -> error
    end
  end

  @doc "The stored checksum of `data` under `algorithm`."
  @spec compute(algorithm(), iodata()) :: String.t()
  def compute(algorithm, data) when algorithm in [:md5, :sha256] do
    tag(algorithm, data |> hash(algorithm) |> Base.encode64())
  end

  # MD5 through `:erlang.md5/1`, which a runtime in FIPS mode allows where
  # `:crypto` refuses it, so rows written with an MD5 stay readable there
  # sobelow_skip ["Crypto.WeakHash"]
  defp hash(data, :md5), do: :erlang.md5(data)
  defp hash(data, :sha256), do: :crypto.hash(:sha256, data)

  @doc "The base64 MD5 of a checksum, or `nil` when it is none or another algorithm."
  @spec md5(term()) :: String.t() | nil
  def md5(checksum) do
    case parse(checksum) do
      {:ok, {:md5, base64}} -> base64
      _ -> nil
    end
  end

  @doc """
  Downloads `blob` with its service and `ctx` and checks the bytes against
  its checksum, whichever algorithm it names. A checksum that cannot be read
  fails the download: the caller asked for verified bytes, and they cannot
  be verified.
  """
  @spec download(struct(), {module(), Context.t()}) :: {:ok, binary()} | {:error, term()}
  def download(blob, {service_mod, %Context{} = ctx}) do
    with {:ok, checksum} <- downloaded_checksum(blob, ctx),
         {:ok, data} <- AshStorage.Pipeline.Service.download(service_mod, blob.key, ctx),
         :ok <- verify(checksum, data, blob.key, ctx) do
      {:ok, data}
    end
  end

  defp downloaded_checksum(blob, ctx) do
    case parse(blob.checksum) do
      {:error, error} ->
        {:error, %{error | service: ctx.service, operation: :download, key: blob.key}}

      ok ->
        ok
    end
  end

  defp verify(nil, _data, _key, _ctx), do: :ok

  defp verify({algorithm, base64}, data, key, ctx) do
    case data |> hash(algorithm) |> Base.encode64() do
      ^base64 ->
        :ok

      actual ->
        {:error,
         %AshStorage.Error.ChecksumMismatch{
           service: ctx.service,
           operation: :download,
           key: key,
           algorithm: algorithm,
           expected: base64,
           actual: actual
         }}
    end
  end
end
