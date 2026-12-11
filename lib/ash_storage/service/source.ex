defmodule AshStorage.Service.Source do
  @moduledoc """
  What `c:AshStorage.Service.upload/3` stores: the bytes the application
  handed over, with their size, their SHA-256 and what is known about them.

  - `:byte_size` and `:checksum` are always set: the size and the SHA-256 of
    the bytes, as `{:sha256, base64}`, computed by the library before the
    upload.
  - `:content_type` and `:filename` are the ones the caller gave, or `nil`.
  - `:path` is a local file that holds the same bytes, when there is one.

  Read the bytes with `stream/1` or `binary/1`, never through `:body`: what
  `:body` holds may change, and those two will keep giving the bytes. Use
  `checksum/2` for the checksum in the algorithm a transport wants.

  A service that wraps another one and hands it different bytes builds a
  source for them with `new/2`.
  """

  @enforce_keys [:body, :byte_size, :checksum]
  defstruct [:body, :byte_size, :checksum, :content_type, :filename, :path]

  @type t :: %__MODULE__{
          body: iodata() | Enumerable.t(),
          byte_size: non_neg_integer(),
          checksum: {:sha256, String.t()},
          content_type: String.t() | nil,
          filename: String.t() | nil,
          path: String.t() | nil
        }

  @chunk_size 65_536

  @doc """
  A source for `data`, with its size and SHA-256 computed.

  ## Options

  - `:filename` - the file's name
  - `:content_type` - the file's MIME type
  - `:path` - a local file that holds the same bytes
  """
  @spec new(iodata(), keyword()) :: t()
  def new(data, opts \\ []) do
    binary = IO.iodata_to_binary(data)

    %__MODULE__{
      body: binary,
      byte_size: byte_size(binary),
      checksum: {:sha256, Base.encode64(:crypto.hash(:sha256, binary))},
      content_type: opts[:content_type],
      filename: opts[:filename],
      path: opts[:path]
    }
  end

  @doc """
  The bytes as an enumerable of binaries of at most 64 KiB. An empty source
  yields nothing.
  """
  @spec stream(t()) :: Enumerable.t()
  def stream(%__MODULE__{body: body}) when is_binary(body) or is_list(body),
    do: chunks(IO.iodata_to_binary(body))

  def stream(%__MODULE__{body: body}), do: Stream.map(body, &IO.iodata_to_binary/1)

  defp chunks(<<>>), do: []

  defp chunks(binary) do
    Stream.unfold(binary, fn
      <<>> -> nil
      <<chunk::binary-size(@chunk_size), rest::binary>> -> {chunk, rest}
      rest -> {rest, <<>>}
    end)
  end

  @doc "The bytes as one binary."
  @spec binary(t()) :: binary()
  def binary(%__MODULE__{body: body}) when is_binary(body), do: body
  def binary(%__MODULE__{body: body}) when is_list(body), do: IO.iodata_to_binary(body)
  def binary(%__MODULE__{} = source), do: source |> stream() |> Enum.join()

  @doc """
  The checksum of the bytes in `algorithm`, as `{algorithm, base64}`. The
  SHA-256 is the one the source carries; an MD5 is computed when asked for.
  """
  @spec checksum(t(), :md5 | :sha256) :: {:md5 | :sha256, String.t()}
  def checksum(%__MODULE__{checksum: checksum}, :sha256), do: checksum

  # `:erlang.md5_*`, which a runtime in FIPS mode allows where `:crypto`
  # refuses MD5
  # sobelow_skip ["Crypto.WeakHash"]
  def checksum(%__MODULE__{} = source, :md5) do
    md5 =
      source
      |> stream()
      |> Enum.reduce(:erlang.md5_init(), &:erlang.md5_update(&2, &1))
      |> :erlang.md5_final()

    {:md5, Base.encode64(md5)}
  end
end
