defmodule AshStorage.Service.HttpStreamTest do
  use ExUnit.Case, async: true

  alias AshStorage.Error
  alias AshStorage.Service.{HttpErrors, HttpStream}
  alias AshStorage.Test.FixedHttpServer

  defp open(responses, opts \\ []) do
    {req_opts, opts} = Keyword.split(opts, [:max_retries])

    [base_url: FixedHttpServer.start_script(responses), url: "/k", retry_delay: fn _ -> 1 end]
    |> Keyword.merge(req_opts)
    |> Req.new()
    |> HttpStream.open(
      [
        service: :files,
        key: "k",
        error: &HttpErrors.from_status(:files, :stream, "k", &1.status, nil)
      ] ++ opts
    )
  end

  defp pieces(count, size), do: for(i <- 1..count, do: :binary.copy(<<rem(i, 256)>>, size))

  # The bytes the server has sent so far, from its last report
  defp sent_so_far(sent \\ 0) do
    receive do
      {:fixed_http_sent, bytes} -> sent_so_far(bytes)
    after
      0 -> sent
    end
  end

  test "the body is handed over chunk by chunk, and nothing is read ahead of the consumer" do
    body = pieces(512, 65_536)
    size = 512 * 65_536

    assert {:ok, stream} = open([{200, [], body}])

    # the server's sends block once the connection's buffers are full
    Process.sleep(300)
    assert sent_so_far() < div(size, 4)

    chunks = Enum.to_list(stream)
    assert length(chunks) > 1
    assert IO.iodata_to_binary(chunks) == IO.iodata_to_binary(body)
    assert_receive {:fixed_http_sent, ^size}

    # the opener is told once that the stream is open, not for each chunk
    refute_received {_ref, :stream}
  end

  test "the reader runs the request on behalf of the process that opened the stream" do
    test = self()

    callers = fn request ->
      send(test, {:callers, Process.get(:"$callers")})
      request
    end

    url = FixedHttpServer.start_script([{200, [], "data"}])

    assert {:ok, stream} =
             [base_url: url, url: "/k"]
             |> Req.new()
             |> Req.Request.append_request_steps(callers: callers)
             |> HttpStream.open(key: "k", error: fn _ -> flunk("refused") end)

    assert "data" == Enum.join(stream)
    assert_received {:callers, [^test | _]}
  end

  test "an enumeration that halts closes the connection" do
    assert {:ok, stream} = open([{200, [{"content-length", "100000"}], ["abc", :stall]}])

    assert ["abc"] = Enum.take(stream, 1)
    assert_receive {:fixed_http_closed, 3}
  end

  test "a stream closed unread closes the connection" do
    assert {:ok, stream} = open([{200, [{"content-length", "100000"}], ["abc", :stall]}])

    assert {:halted, nil} = Enumerable.reduce(stream, {:halt, nil}, fn _, acc -> {:halt, acc} end)
    assert_receive {:fixed_http_closed, 3}
  end

  test "the reader stops when the process that opened the stream ends" do
    url = FixedHttpServer.start_script([{200, [{"content-length", "100000"}], ["abc", :stall]}])
    test = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        {:ok, _stream} =
          HttpStream.open(Req.new(base_url: url, url: "/k"),
            key: "k",
            error: &HttpErrors.from_status(nil, :stream, "k", &1.status, nil)
          )

        send(test, :opened)
      end)

    # the first request of a test run can take long on a busy machine
    assert_receive :opened, 30_000
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
    assert_receive {:fixed_http_closed, 3}
  end

  test "the reader stops when the process that reads the stream ends" do
    assert {:ok, stream} = open([{200, [{"content-length", "100000"}], ["abc", :stall]}])
    test = self()

    pid =
      spawn(fn ->
        Enum.each(stream, fn chunk ->
          send(test, {:chunk, chunk})
          Process.sleep(:infinity)
        end)
      end)

    assert_receive {:chunk, "abc"}
    Process.exit(pid, :kill)
    assert_receive {:fixed_http_closed, 3}
  end

  test "a stream that is not read within the idle limit is closed" do
    assert {:ok, stream} =
             open([{200, [{"content-length", "100000"}], ["abc", :stall]}], idle_timeout: 50)

    assert_receive {:fixed_http_closed, 3}, 1_000

    assert_raise Error.Unavailable, fn -> Enum.to_list(stream) end
  end

  test "a failure before the first chunk is tried again" do
    assert {:ok, stream} =
             open([
               {200, [{"content-length", "4"}], [:hang_up]},
               {503, [], ""},
               {200, [], "data"}
             ])

    assert "data" == stream |> Enum.to_list() |> IO.iodata_to_binary()

    for _ <- 1..3, do: assert_receive({:fixed_http_request, "GET /k " <> _})
  end

  test "a failure after the first chunk raises Unavailable, and is not tried again" do
    assert {:ok, stream} =
             open([
               {200, [{"content-length", "100"}], ["abc", :hang_up]},
               {200, [], String.duplicate("x", 100)}
             ])

    assert_raise Error.Unavailable, fn -> Enum.to_list(stream) end

    assert_receive {:fixed_http_request, _}
    refute_receive {:fixed_http_request, _}, 100
  end

  test "no response is Unavailable, once the retries are spent" do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)

    assert {:error, %Error.Unavailable{service: :files, operation: :stream, key: "k"}} =
             [base_url: "http://127.0.0.1:#{port}", url: "/k", retry_delay: fn _ -> 1 end]
             |> Req.new()
             |> HttpStream.open(
               service: :files,
               key: "k",
               error: fn _ -> flunk("no response") end
             )
  end

  test "a refusal is the service's error, before anything is returned" do
    assert {:error, %Error.NotFound{service: :files, operation: :stream, key: "k"}} =
             open([{404, [], "<Error/>"}])

    assert {:error, %Error.Denied{}} = open([{403, [], ""}])
  end

  test "an empty body is an empty stream" do
    assert {:ok, []} = open([{200, [], ""}])
  end

  describe "the read pool" do
    test "a read that finds no connection free is Unavailable, and the next one opens" do
      url = FixedHttpServer.start_script([{200, [{"content-length", "100000"}], ["abc", :stall]}])

      # The wait is an option of the request, not of the pool: the three
      # reads share one pool, and only the one that must fail waits briefly.
      open = fn wait ->
        [base_url: url, url: "/k", finch: HttpStream.read_pool(1, wait)]
        |> Req.new()
        |> HttpStream.open(
          service: :files,
          key: "k",
          error: fn _ -> flunk("refused") end
        )
      end

      assert {:ok, held} = open.(30_000)

      assert {:error,
              %Error.Unavailable{
                service: :files,
                operation: :stream,
                key: "k",
                reason: :pool_timeout
              }} = open.(50)

      assert {:halted, nil} = Enumerable.reduce(held, {:halt, nil}, fn _, acc -> {:halt, acc} end)
      assert_receive {:fixed_http_closed, 3}

      assert {:ok, third} = open.(30_000)
      assert ["abc"] = Enum.take(third, 1)

      assert_received {:fixed_http_request, _}
      assert_received {:fixed_http_request, _}
      refute_received {:fixed_http_request, _}
    end

    test "is HTTP/1, of the given size, waited for the given time" do
      assert [size: 3, protocols: [:http1], pool_timeout: 700] == HttpStream.read_pool(3, 700)

      assert [
               size: 3,
               protocols: [:http1],
               pool_timeout: 700,
               conn_opts: [transport_opts: [versions: [:"tlsv1.2"]]]
             ] == HttpStream.read_pool(3, 700, transport_opts: [versions: [:"tlsv1.2"]])
    end

    test "takes its size and its wait from the service's options, 50 and 5000 by default" do
      assert {:ok, {50, 5_000}} == HttpStream.read_pool_options([])

      assert {:ok, {2, 10}} ==
               HttpStream.read_pool_options(read_pool_size: 2, read_pool_timeout: 10)

      for size <- [0, -1, "5", 1.5, nil] do
        assert {:error, :invalid_read_pool_size} ==
                 HttpStream.read_pool_options(read_pool_size: size)

        assert {:error, :invalid_read_pool_timeout} ==
                 HttpStream.read_pool_options(read_pool_timeout: size)
      end
    end
  end

  describe "a range" do
    test "is the body of a 206" do
      assert {:ok, stream} = open([{206, [], "345"}], range: {3, 5})
      assert ["345"] = Enum.to_list(stream)
    end

    test "past the end, a 416, is an empty stream" do
      assert {:ok, []} =
               open([{416, [], "<Error><Code>InvalidRange</Code></Error>"}], range: {12, 14})
    end

    test "answered with the whole file is Unavailable, and the file is not read" do
      response = {200, [{"content-length", "100000"}], ["0123456789", :stall]}

      assert {:error, %Error.Unavailable{reason: :range_ignored, key: "k"}} =
               open([response], range: {3, 5})

      assert_receive {:fixed_http_closed, 10}
    end

    test "is the value of a Range header" do
      assert "bytes=3-5" == HttpStream.bytes({3, 5})
      assert "bytes=7-" == HttpStream.bytes({7, nil})
    end
  end
end
