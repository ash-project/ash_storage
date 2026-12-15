defmodule AshStorage.Plug.StreamedBody do
  @moduledoc false
  # A service's stream sent as a response body, for the plugs that stream.
  # The first chunk is read before the response starts, so that a failure up
  # to then is still a status; the rest is sent with `Plug.Conn.chunk/2` a
  # chunk at a time. A failure of the service after that is raised, and the
  # response is not completed. A client that leaves stops the read.

  @errors AshStorage.Pipeline.Service.errors()

  @typedoc "What `open/1` read: nothing, or the first chunk and the rest"
  @type t :: :empty | {iodata(), Enumerable.continuation()}

  @doc """
  Reads the first chunk of `enumerable`. An error of `AshStorage.Error`
  raised before it is returned.
  """
  @spec open(Enumerable.t()) :: {:ok, t()} | {:error, Exception.t()}
  def open(enumerable) do
    case Enumerable.reduce(enumerable, {:cont, nil}, fn chunk, _acc -> {:suspend, chunk} end) do
      {:suspended, chunk, continuation} -> {:ok, {chunk, continuation}}
      {done, _acc} when done in [:done, :halted] -> {:ok, :empty}
    end
  rescue
    error in @errors -> {:error, error}
  end

  @doc "Closes `enumerable` unread."
  @spec close(Enumerable.t()) :: :ok
  def close(enumerable) do
    Enumerable.reduce(enumerable, {:halt, nil}, fn _chunk, acc -> {:halt, acc} end)
    :ok
  end

  @doc """
  Sends the body on a response begun with `Plug.Conn.send_chunked/2`, until
  the stream ends or the client leaves, and closes the stream in the second
  case.
  """
  @spec write(Plug.Conn.t(), t()) :: Plug.Conn.t()
  def write(conn, :empty), do: conn

  def write(conn, {chunk, continuation}) do
    case Plug.Conn.chunk(conn, chunk) do
      {:ok, conn} ->
        case continuation.({:cont, nil}) do
          {:suspended, chunk, continuation} -> write(conn, {chunk, continuation})
          {_done, _acc} -> conn
        end

      {:error, _reason} ->
        continuation.({:halt, nil})
        conn
    end
  end
end
