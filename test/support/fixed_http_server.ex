defmodule AshStorage.Test.FixedHttpServer do
  @moduledoc false
  # An HTTP server on a local port that answers every request with the same
  # status, headers and body, for tests of how a service reads a response.
  # `start/3` returns its base URL; the server stops with the test. It sends
  # the test process `{:fixed_http_request, head}` for each request, with the
  # request line and headers as one binary.
  #
  # `start_script/1` answers the first connection with the first response
  # of the list, the next with the next, and every later one with the last.
  # A response's body is a list of steps, sent in order:
  #
  # - a binary is sent as it is, after which the test process gets
  #   `{:fixed_http_sent, bytes}` with the bytes of the body sent so far;
  # - `{:sleep, ms}` waits;
  # - `:stall` sends nothing more and waits for the client to close the
  #   connection;
  # - `:hang_up` closes the connection.
  #
  # The `content-length` is the size of all the binaries, unless the
  # headers give one. When the client closes the connection the test
  # process gets `{:fixed_http_closed, bytes}`.

  @type step :: binary() | {:sleep, non_neg_integer()} | :stall | :hang_up

  @spec start(pos_integer(), [{String.t(), String.t()}], binary()) :: String.t()
  def start(status, headers \\ [], body \\ "") do
    start_script([{status, headers, body}])
  end

  @spec start_script([{pos_integer(), [{String.t(), String.t()}], binary() | [step()]}]) ::
          String.t()
  def start_script([_ | _] = responses) do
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
    pid = spawn(fn -> accept(socket, parent, responses) end)
    :ok = :gen_tcp.controlling_process(socket, pid)

    ExUnit.Callbacks.on_exit(fn -> Process.exit(pid, :kill) end)

    "http://127.0.0.1:#{port}"
  end

  defp accept(socket, parent, [response | rest]) do
    case :gen_tcp.accept(socket) do
      {:ok, client} ->
        with {:ok, head} <- read_request(client, <<>>),
             do: send(parent, {:fixed_http_request, head})

        # Each connection is answered by a separate process, so that a
        # stalled answer does not hold up the next connection
        pid = spawn_link(fn -> serve(client, parent, response) end)
        :ok = :gen_tcp.controlling_process(client, pid)
        send(pid, :go)

        accept(socket, parent, if(rest == [], do: [response], else: rest))

      {:error, _} ->
        :ok
    end
  end

  defp serve(client, parent, {status, headers, body}) do
    receive do
      :go -> :ok
    end

    if is_binary(body),
      do: respond(client, parent, status, headers, [body], false),
      else: respond(client, parent, status, headers, body, true)

    :gen_tcp.close(client)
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

  defp respond(client, parent, status, headers, steps, report?) do
    header_lines = Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end)

    length =
      if Enum.any?(headers, fn {name, _} -> String.downcase(name) == "content-length" end),
        do: [],
        else: ["content-length: ", Integer.to_string(body_size(steps)), "\r\n"]

    :gen_tcp.send(client, [
      "HTTP/1.1 #{status} Status\r\n",
      header_lines,
      length,
      "connection: close\r\n\r\n"
    ])

    run(steps, client, parent, 0, report?)
  end

  defp body_size(steps),
    do: steps |> Enum.filter(&is_binary/1) |> Enum.map(&byte_size/1) |> Enum.sum()

  defp run([], _client, _parent, _sent, _report?), do: :ok

  defp run([data | steps], client, parent, sent, report?) when is_binary(data) do
    case :gen_tcp.send(client, data) do
      :ok ->
        sent = sent + byte_size(data)
        if report?, do: send(parent, {:fixed_http_sent, sent})
        run(steps, client, parent, sent, report?)

      {:error, _} ->
        send(parent, {:fixed_http_closed, sent})
    end
  end

  defp run([{:sleep, ms} | steps], client, parent, sent, report?) do
    Process.sleep(ms)
    run(steps, client, parent, sent, report?)
  end

  defp run([:stall | _], client, parent, sent, _report?) do
    wait_for_close(client)
    send(parent, {:fixed_http_closed, sent})
  end

  defp run([:hang_up | _], _client, _parent, _sent, _report?), do: :ok

  defp wait_for_close(client) do
    case :gen_tcp.recv(client, 0) do
      {:ok, _} -> wait_for_close(client)
      {:error, _} -> :ok
    end
  end
end
