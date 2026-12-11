defmodule AshStorage.Test.FixedHttpServer do
  @moduledoc false
  # An HTTP server on a local port that answers every request with the same
  # status, headers and body, for tests of how a service reads a response.
  # `start/3` returns its base URL; the server stops with the test. It sends
  # the test process `{:fixed_http_request, head}` for each request, with the
  # request line and headers as one binary.

  @spec start(pos_integer(), [{String.t(), String.t()}], binary()) :: String.t()
  def start(status, headers \\ [], body \\ "") do
    {:ok, socket} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(socket)
    parent = self()
    pid = spawn(fn -> accept(socket, parent, status, headers, body) end)
    :ok = :gen_tcp.controlling_process(socket, pid)

    ExUnit.Callbacks.on_exit(fn -> Process.exit(pid, :kill) end)

    "http://127.0.0.1:#{port}"
  end

  defp accept(socket, parent, status, headers, body) do
    case :gen_tcp.accept(socket) do
      {:ok, client} ->
        with {:ok, head} <- read_request(client, <<>>),
             do: send(parent, {:fixed_http_request, head})

        respond(client, status, headers, body)
        :gen_tcp.close(client)
        accept(socket, parent, status, headers, body)

      {:error, _} ->
        :ok
    end
  end

  # Reads the head and as much of the body as it announces; returns the head
  defp read_request(client, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        case Regex.run(~r/content-length:\s*(\d+)/i, head) do
          [_, length] -> read_body(client, byte_size(rest), String.to_integer(length))
          _ -> :ok
        end

        {:ok, head}

      [_] ->
        case :gen_tcp.recv(client, 0, 5_000) do
          {:ok, chunk} -> read_request(client, buffer <> chunk)
          {:error, _} -> :ok
        end
    end
  end

  defp read_body(_client, read, length) when read >= length, do: :ok

  defp read_body(client, read, length) do
    case :gen_tcp.recv(client, 0, 5_000) do
      {:ok, chunk} -> read_body(client, read + byte_size(chunk), length)
      {:error, _} -> :ok
    end
  end

  defp respond(client, status, headers, body) do
    header_lines = Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end)

    :gen_tcp.send(client, [
      "HTTP/1.1 #{status} Status\r\n",
      header_lines,
      "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n",
      body
    ])
  end
end
