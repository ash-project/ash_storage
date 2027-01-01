defmodule AshStorage.Pipeline.Source do
  @moduledoc false
  # The caller's input to an upload. Accepted shapes:
  #
  #   * `%Ash.Type.File{}` - opened and read in binary mode.
  #   * `%File.Stream{}`   - collected into a single binary.
  #   * `%Plug.Upload{}`   - read from its path. Matched by its `__struct__`
  #     so that `:plug` is not needed at compile time; without the clause its
  #     `:path` string would be taken for the bytes.
  #   * binary             - the bytes themselves, not a path.
  #   * iodata             - flattened into a binary.
  #
  # `checksum` is the blob's checksum, the SHA-256 in its stored form;
  # `sha256` is the base64 digest.

  defstruct [
    :data,
    :byte_size,
    :checksum,
    :sha256,
    :filename,
    :content_type,
    :path,
    metadata: %{}
  ]

  @type t :: %__MODULE__{
          data: binary(),
          byte_size: non_neg_integer(),
          checksum: String.t(),
          sha256: String.t(),
          filename: String.t(),
          content_type: String.t(),
          metadata: map(),
          path: String.t() | nil
        }

  @default_filename "upload"
  @default_content_type "application/octet-stream"

  @doc """
  Reads `io`. `:filename`, `:content_type` and `:metadata` come from `opts`;
  for an `Ash.Type.File` a missing filename or content type comes from the
  file.
  """
  @spec new(term(), keyword()) :: t()
  def new(io, opts \\ []) do
    data = read(io)
    {filename, content_type} = name_and_type(io)
    sha256 = Base.encode64(:crypto.hash(:sha256, data))

    %__MODULE__{
      data: data,
      byte_size: byte_size(data),
      checksum: AshStorage.Checksum.tag(:sha256, sha256),
      sha256: sha256,
      filename: opts[:filename] || filename,
      content_type: opts[:content_type] || content_type,
      metadata: opts[:metadata] || %{},
      path: path(io)
    }
  end

  @doc """
  The size of the file behind `io` when it has a path, read from the file
  system without opening it; `nil` for any other input or a path that
  cannot be read.
  """
  @spec size_on_disk(term()) :: non_neg_integer() | nil
  def size_on_disk(io) do
    with path when is_binary(path) <- path(io),
         {:ok, %File.Stat{size: size}} <- File.stat(path) do
      size
    else
      _ -> nil
    end
  end

  @doc """
  The `AshStorage.Service.Source` a service's `upload/3` gets for `source`.
  """
  @spec to_service(t()) :: AshStorage.Service.Source.t()
  def to_service(%__MODULE__{} = source) do
    %AshStorage.Service.Source{
      body: source.data,
      byte_size: source.byte_size,
      checksum: {:sha256, source.sha256},
      content_type: source.content_type,
      filename: source.filename,
      path: source.path
    }
  end

  @doc """
  The filename and content type an `Ash.Type.File` declares, with
  `"upload"` and `"application/octet-stream"` for what it does not declare
  and for any other input.
  """
  @spec name_and_type(term()) :: {String.t(), String.t()}
  def name_and_type(%Ash.Type.File{} = file) do
    {file_value(file, :filename, @default_filename),
     file_value(file, :content_type, @default_content_type)}
  end

  def name_and_type(_io), do: {@default_filename, @default_content_type}

  @doc """
  Calls `fun` with a local path holding the source's bytes: the input's own
  file when it has one, otherwise a temporary file that only the
  application's user can reach, removed afterwards.
  """
  @spec with_local_path(t(), (String.t() -> result)) :: result when result: term()
  def with_local_path(%__MODULE__{path: path}, fun) when is_binary(path), do: fun.(path)

  # sobelow_skip ["Traversal.FileModule"]
  def with_local_path(%__MODULE__{data: data}, fun) do
    AshStorage.Pipeline.Temp.with_directory(fn directory ->
      path = Path.join(directory, "source")
      File.write!(path, data)
      fun.(path)
    end)
  end

  defp read(%Ash.Type.File{} = file) do
    {:ok, device} = Ash.Type.File.open(file, [:read, :binary])
    data = IO.binread(device, :eof)
    File.close(device)

    # an empty file has nothing before its end
    if data == :eof, do: "", else: data
  end

  defp read(%File.Stream{} = stream), do: Enum.into(stream, <<>>, &IO.iodata_to_binary/1)

  # sobelow_skip ["Traversal.FileModule"]
  defp read(%{__struct__: Plug.Upload, path: path}) when is_binary(path), do: File.read!(path)

  defp read(data) when is_binary(data), do: data
  defp read(data) when is_list(data), do: IO.iodata_to_binary(data)

  defp path(%Ash.Type.File{} = file) do
    case Ash.Type.File.path(file) do
      {:ok, path} -> path
      _ -> nil
    end
  end

  defp path(%File.Stream{path: path}), do: path
  defp path(%{__struct__: Plug.Upload, path: path}) when is_binary(path), do: path
  defp path(_io), do: nil

  # `Ash.Type.File.filename/1` and `content_type/1` are missing from older Ash
  # versions
  defp file_value(file, function, default) do
    with true <- function_exported?(Ash.Type.File, function, 1),
         {:ok, value} when is_binary(value) <- apply(Ash.Type.File, function, [file]) do
      value
    else
      _ -> default
    end
  end
end
