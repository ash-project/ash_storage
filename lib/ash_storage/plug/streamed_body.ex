defmodule AshStorage.Plug.StreamedBody do
  @moduledoc false
  # A service's stream sent as a response body, for the plugs that stream.
  # The first chunk is read before the response starts, so that a failure up
  # to then is still a status; the rest is sent with `Plug.Conn.chunk/2` a
  # chunk at a time. A failure of the service after that is raised, and the
  # response is not completed. A client that leaves stops the read.

  # plug is optional, and the plugs, the callers of this module, are defined
  # only where it is present
  @compile {:no_warn_undefined, Plug.Conn}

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
  Sends the body on a response begun with `Plug.Conn.send_chunked/2`, at
  most `limit` bytes. Returns how it ended and the bytes sent:

  - `:done` - the stream ended
  - `:closed` - the client left; the stream is closed
  - `:cut` - the stream had more than `limit` bytes; the rest is not read
  """
  @spec write(Plug.Conn.t(), t(), non_neg_integer() | :infinity) ::
          {:done | :closed | :cut, Plug.Conn.t(), non_neg_integer()}
  def write(conn, body, limit \\ :infinity)

  def write(conn, :empty, _limit), do: {:done, conn, 0}
  def write(conn, {chunk, continuation}, limit), do: write(conn, chunk, continuation, limit, 0)

  defp write(conn, chunk, continuation, limit, sent) do
    {chunk, over?} = fit(chunk, limit, sent)

    case Plug.Conn.chunk(conn, chunk) do
      {:ok, conn} ->
        sent = sent + IO.iodata_length(chunk)

        if over? do
          continuation.({:halt, nil})
          {:cut, conn, sent}
        else
          case continuation.({:cont, nil}) do
            {:suspended, chunk, continuation} -> write(conn, chunk, continuation, limit, sent)
            {_done, _acc} -> {:done, conn, sent}
          end
        end

      {:error, _reason} ->
        continuation.({:halt, nil})
        {:closed, conn, sent}
    end
  end

  # The part of `chunk` within `limit`, and whether some of it was beyond
  defp fit(chunk, :infinity, _sent), do: {chunk, false}

  defp fit(chunk, limit, sent) do
    size = IO.iodata_length(chunk)

    if sent + size <= limit,
      do: {chunk, false},
      else: {binary_part(IO.iodata_to_binary(chunk), 0, limit - sent), true}
  end
end
