if Code.ensure_loaded?(Req) do
  defmodule AshStorage.Service.HttpStream do
    @moduledoc false
    # The stream of a file read over HTTP, for the `stream/3` of S3 and
    # AzureBlob.
    #
    # A reader process runs the request with Req. Its `into:` function hands
    # over one chunk for each demand and does not return to Finch until it is
    # asked for the next, so the connection is read no faster than the stream
    # is consumed. Any process may consume the stream; the reader answers
    # whoever asks.
    #
    # `open/2` waits for the response's status: a refusal is returned as an
    # error, a success as `{:ok, enumerable}`. A failure before the first
    # chunk was handed over is retried as Req's `retry: :transient` would;
    # after it nothing is retried and the enumerable raises
    # `AshStorage.Error.Unavailable`.
    #
    # The reader is not linked to anyone. A watcher monitors the process that
    # opened the stream, then the last one that asked for a chunk, and stops
    # the reader when that process ends, also while the reader waits for the
    # server. The reader stops when the enumeration halts, and when no chunk
    # is asked for during the idle limit. Stopping closes the connection.
    #
    # Reads go through a pool apart from the service's other requests, sized
    # by the service's options (`read_pool/3`): an open stream holds one of its
    # connections until it ends, and a read that finds none free within the
    # pool's timeout is `AshStorage.Error.Unavailable` with the reason
    # `:pool_timeout`. The pool is HTTP/1 only: the reader holds the service
    # back by not reading the socket, which a connection read by another
    # process would not allow.

    alias AshStorage.Error
    alias AshStorage.Plug.ResponseMetadata

    # How long the reader waits for the next demand before it closes the
    # connection, so that a stream left unread does not hold one
    @idle_timeout 60_000

    # The most of an error response's body that is kept, for its error code
    @error_body_limit 65_536

    # What Req's `retry: :transient` retries
    @transient_statuses [408, 429, 500, 502, 503, 504]
    @transient_reasons [:timeout, :econnrefused, :closed]

    @state {__MODULE__, :state}

    @default_read_pool_size 50
    @default_read_pool_timeout 5_000

    # How Finch's error starts when its pool gives no connection in time;
    # Finch raises a `RuntimeError` for it, with this text
    @pool_timeout_message "Finch was unable to provide a connection within the timeout"

    @typedoc """
    - `:service` and `:key` - for the errors
    - `:range` - the range the request asks for, or `nil`. With a range only
      a `206` is the file, a `416` is an empty stream and a `200` an
      `AshStorage.Error.Unavailable`: the whole file is not handed to a
      caller that asked for a part. Without one only a `200` is the file.
    - `:error` - the error of any other response, given the response with
      the start of its body
    """
    @type option ::
            {:service, atom() | nil}
            | {:key, String.t()}
            | {:range, {non_neg_integer(), non_neg_integer() | nil} | nil}
            | {:error, (Req.Response.t() -> Error.t())}
            | {:idle_timeout, timeout()}

    @doc """
    The size and the timeout of the read pool from a service's options:
    `:read_pool_size`, 50 by default, and `:read_pool_timeout` in
    milliseconds, 5000 by default, each a positive integer.
    """
    @spec read_pool_options(keyword()) ::
            {:ok, {pos_integer(), pos_integer()}}
            | {:error, :invalid_read_pool_size | :invalid_read_pool_timeout}
    def read_pool_options(service_opts) do
      size = Keyword.get(service_opts, :read_pool_size, @default_read_pool_size)
      timeout = Keyword.get(service_opts, :read_pool_timeout, @default_read_pool_timeout)

      cond do
        not positive_integer?(size) -> {:error, :invalid_read_pool_size}
        not positive_integer?(timeout) -> {:error, :invalid_read_pool_timeout}
        true -> {:ok, {size, timeout}}
      end
    end

    @doc """
    What a service's `validate_options/2` says of the read pool options that
    are not positive integers. A value from `:tenant_opts` is checked at the
    read.
    """
    @spec read_pool_problems(keyword()) :: [String.t()]
    def read_pool_problems(service_opts) do
      for option <- [:read_pool_size, :read_pool_timeout],
          {:ok, value} <- [Keyword.fetch(service_opts, option)],
          not positive_integer?(value),
          do: "is defined with `#{inspect(option)}` that is not a positive integer"
    end

    @doc """
    What a service's `validate_options/2` says of a `:cache_control` that is
    not a header value.
    """
    @spec cache_control_problems(keyword()) :: [String.t()]
    def cache_control_problems(service_opts) do
      case Keyword.fetch(service_opts, :cache_control) do
        {:ok, value} ->
          if ResponseMetadata.header_value?(value),
            do: [],
            else: ["is defined with `:cache_control` that is not a header value"]

        :error ->
          []
      end
    end

    defp positive_integer?(value), do: is_integer(value) and value > 0

    @doc """
    Req's `finch:` option for a read: a pool of `size` HTTP/1 connections,
    waited for `timeout` milliseconds, with `conn_opts` for its connections.
    Req starts one such pool for each set of options and shares it between
    the requests that give the same.
    """
    @spec read_pool(pos_integer(), pos_integer(), keyword()) :: keyword()
    def read_pool(size, timeout, conn_opts \\ []) do
      pool = [size: size, protocols: [:http1], pool_timeout: timeout]
      if conn_opts == [], do: pool, else: pool ++ [conn_opts: conn_opts]
    end

    @doc """
    The value of a `Range` header for `{first, last}`.
    """
    @spec bytes({non_neg_integer(), non_neg_integer() | nil}) :: String.t()
    def bytes({first, nil}), do: "bytes=#{first}-"
    def bytes({first, last}), do: "bytes=#{first}-#{last}"

    @doc """
    Sends `request` and returns the stream of its body.
    """
    @spec open(Req.Request.t(), [option()]) :: {:ok, Enumerable.t()} | {:error, Error.t()}
    def open(%Req.Request{} = request, opts) do
      ref = make_ref()
      opener = self()
      callers = [opener | Process.get(:"$callers", [])]

      reader =
        spawn(fn ->
          Process.put(:"$callers", callers)
          read(request, opener, ref, opts)
        end)

      monitor = Process.monitor(reader)

      receive do
        {^ref, :stream} ->
          Process.demonitor(monitor, [:flush])
          {:ok, enumerable(reader, ref, opts)}

        {^ref, :empty} ->
          Process.demonitor(monitor, [:flush])
          {:ok, []}

        {^ref, {:error, error}} ->
          Process.demonitor(monitor, [:flush])
          {:error, error}

        {:DOWN, ^monitor, :process, ^reader, _reason} ->
          {:error, closed(opts)}
      end
    end

    # -- The consumer's side --

    defp enumerable(reader, ref, opts) do
      Stream.resource(
        fn -> %{reader: reader, ref: ref, opts: opts, done: false} end,
        fn
          %{done: true} = stream -> {:halt, stream}
          stream -> next(stream)
        end,
        fn
          %{done: true} -> :ok
          stream -> stop(stream.reader)
        end
      )
    end

    defp next(%{reader: reader, ref: ref} = stream) do
      monitor = Process.monitor(reader)
      send(reader, {ref, :next, self()})

      receive do
        {^ref, {:chunk, data}} ->
          Process.demonitor(monitor, [:flush])
          {[data], stream}

        {^ref, :done} ->
          Process.demonitor(monitor, [:flush])
          {:halt, %{stream | done: true}}

        {^ref, {:error, error}} ->
          Process.demonitor(monitor, [:flush])
          raise error

        {:DOWN, ^monitor, :process, ^reader, _reason} ->
          raise closed(stream.opts)
      end
    end

    # The reader may be waiting for the server, where no message reaches it:
    # it is stopped, and the connection it holds is closed with it
    defp stop(reader) do
      monitor = Process.monitor(reader)
      Process.exit(reader, :kill)

      receive do
        {:DOWN, ^monitor, :process, ^reader, _reason} -> :ok
      end
    end

    defp watch(reader, watched) do
      reader_monitor = Process.monitor(reader)
      watch(reader, reader_monitor, watched, Process.monitor(watched))
    end

    defp watch(reader, reader_monitor, watched, monitor) do
      receive do
        {:watch, ^watched} ->
          watch(reader, reader_monitor, watched, monitor)

        {:watch, pid} ->
          Process.demonitor(monitor, [:flush])
          watch(reader, reader_monitor, pid, Process.monitor(pid))

        {:DOWN, ^monitor, :process, _pid, _reason} ->
          stop(reader)

        {:DOWN, ^reader_monitor, :process, _pid, _reason} ->
          :ok
      end
    end

    # -- The reader --

    defp read(request, opener, ref, opts) do
      range = Keyword.get(opts, :range)
      reader = self()

      Process.put(@state, %{
        ref: ref,
        opener: opener,
        opts: opts,
        statuses: if(range, do: [206], else: [200]),
        range: range,
        watcher: spawn(fn -> watch(reader, opener) end),
        idle_timeout: Keyword.get(opts, :idle_timeout, @idle_timeout),
        opened: false,
        sent: false,
        stopped: false
      })

      result = request(request)
      finish(result, Process.get(@state))
    end

    defp request(request) do
      Req.request(request, into: &into/2, retry: &retry?/2)
    rescue
      error in RuntimeError ->
        if String.starts_with?(error.message, @pool_timeout_message),
          do: {:error, :pool_timeout},
          else: reraise(error, __STACKTRACE__)
    end

    defp into({:data, data}, {request, response}) do
      state = Process.get(@state)

      cond do
        response.status in state.statuses ->
          hand_over(data, {request, response}, state)

        # A success that is not the file asked for: read no further
        response.status in 200..299 ->
          {:halt, {request, response}}

        true ->
          {:cont, {request, keep(response, data)}}
      end
    end

    defp keep(%{body: body} = response, data) when byte_size(body) < @error_body_limit,
      do: %{response | body: body <> data}

    defp keep(response, _data), do: response

    defp hand_over(data, acc, state) do
      unless state.opened, do: send(state.opener, {state.ref, :stream})
      state = %{state | opened: true}

      case demand(state) do
        {:next, from} ->
          send(from, {state.ref, {:chunk, data}})
          Process.put(@state, %{state | sent: true})
          {:cont, acc}

        :stop ->
          Process.put(@state, %{state | stopped: true})
          {:halt, acc}
      end
    end

    defp demand(%{ref: ref} = state) do
      receive do
        {^ref, :next, from} ->
          send(state.watcher, {:watch, from})
          {:next, from}
      after
        state.idle_timeout -> :stop
      end
    end

    # Nothing is tried again once a chunk has gone out
    defp retry?(_request, response_or_exception) do
      not Process.get(@state).sent and transient?(response_or_exception)
    end

    defp transient?(%Req.Response{status: status}), do: status in @transient_statuses
    defp transient?(%Req.TransportError{reason: reason}), do: reason in @transient_reasons

    defp transient?(%Req.HTTPError{protocol: :http2, reason: reason}),
      do: reason in [:unprocessed, :pool_not_available]

    defp transient?(_exception), do: false

    defp finish(_result, %{stopped: true}), do: :ok

    defp finish(result, %{opened: false} = state) do
      send(state.opener, {state.ref, opening(result, state)})
    end

    defp finish(result, state) do
      last =
        case result do
          {:ok, _response} -> :done
          {:error, exception} -> {:error, transport_error(exception, state.opts)}
        end

      case demand(state) do
        {:next, from} -> send(from, {state.ref, last})
        :stop -> :ok
      end
    end

    # The response of a stream that has not handed anything over: a status
    # that is the file but no body, or a refusal
    defp opening({:ok, %Req.Response{status: 200}}, %{range: nil}), do: :empty
    defp opening({:ok, %Req.Response{status: 206}}, %{range: {_, _}}), do: :empty
    defp opening({:ok, %Req.Response{status: 416}}, %{range: {_, _}}), do: :empty

    defp opening({:ok, %Req.Response{status: 200}}, %{range: {_, _}, opts: opts}) do
      {:error,
       %Error.Unavailable{
         service: opts[:service],
         operation: :stream,
         key: opts[:key],
         reason: :range_ignored
       }}
    end

    defp opening({:ok, %Req.Response{} = response}, %{opts: opts}),
      do: {:error, Keyword.fetch!(opts, :error).(response)}

    defp opening({:error, :pool_timeout}, %{opts: opts}) do
      {:error,
       %Error.Unavailable{
         service: opts[:service],
         operation: :stream,
         key: opts[:key],
         reason: :pool_timeout
       }}
    end

    defp opening({:error, exception}, %{opts: opts}),
      do: {:error, transport_error(exception, opts)}

    defp transport_error(exception, opts),
      do:
        AshStorage.Service.HttpErrors.from_transport(
          opts[:service],
          :stream,
          opts[:key],
          exception
        )

    defp closed(opts) do
      %Error.Unavailable{
        service: opts[:service],
        operation: :stream,
        key: opts[:key],
        reason: :closed
      }
    end
  end
end
