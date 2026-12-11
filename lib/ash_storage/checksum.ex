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
  @type error :: {:invalid_checksum, :unknown_algorithm | :malformed, term()}

  @algorithms %{"md5" => :md5, "sha256" => :sha256}

  @doc """
  Reads a stored or declared checksum: `{:ok, {algorithm, base64}}`, `{:ok,
  nil}` for none (`nil` or `""`), or `{:error, {:invalid_checksum, reason,
  value}}`: `:unknown_algorithm` for a tag outside the set, `:malformed` for
  an empty digest or something that is not a string.
  """
  @spec parse(term()) :: {:ok, t() | nil} | {:error, error()}
  def parse(value) when value in [nil, ""], do: {:ok, nil}

  def parse(value) when is_binary(value) do
    case String.split(value, ":", parts: 2) do
      [bare] -> {:ok, {:md5, bare}}
      [tag, digest] when tag != "" and digest != "" -> algorithm(tag, digest, value)
      _ -> {:error, {:invalid_checksum, :malformed, value}}
    end
  end

  def parse(value), do: {:error, {:invalid_checksum, :malformed, value}}

  defp algorithm(tag, digest, value) do
    case Map.fetch(@algorithms, tag) do
      {:ok, algorithm} -> {:ok, {algorithm, digest}}
      :error -> {:error, {:invalid_checksum, :unknown_algorithm, value}}
    end
  end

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
    tag(algorithm, algorithm |> :crypto.hash(data) |> Base.encode64())
  end

  @doc "The base64 MD5 of a checksum, or `nil` when it is none or another algorithm."
  @spec md5(term()) :: String.t() | nil
  def md5(checksum) do
    case parse(checksum) do
      {:ok, {:md5, base64}} -> base64
      _ -> nil
    end
  end

  @doc """
  Downloads `blob` with its service and `ctx` and checks the bytes against its checksum. An
  MD5 goes to the service as the context's `expected_md5`, which every
  service checks; a SHA-256 is checked here after the download, since no
  service checks one. A checksum that cannot be read fails the download: the
  caller asked for verified bytes, and they cannot be verified.
  """
  @spec download(struct(), {module(), Context.t()}) :: {:ok, binary()} | {:error, term()}
  def download(blob, {service_mod, %Context{} = ctx}) do
    case parse(blob.checksum) do
      {:ok, {:sha256, base64}} ->
        with {:ok, data} <- service_mod.download(blob.key, Context.put_expected_md5(ctx, nil)),
             :ok <- verify_sha256(base64, data, blob.key, ctx) do
          {:ok, data}
        end

      {:ok, checksum} ->
        md5 = if checksum, do: elem(checksum, 1)
        service_mod.download(blob.key, Context.put_expected_md5(ctx, md5))

      error ->
        error
    end
  end

  defp verify_sha256(base64, data, key, ctx) do
    case :sha256 |> :crypto.hash(data) |> Base.encode64() do
      ^base64 ->
        :ok

      actual ->
        {:error,
         %AshStorage.Error.ChecksumMismatch{
           service: ctx.service,
           operation: :download,
           key: key,
           algorithm: :sha256,
           expected: base64,
           actual: actual
         }}
    end
  end
end
