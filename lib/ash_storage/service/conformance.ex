defmodule AshStorage.Service.Conformance do
  @moduledoc """
  A test suite that checks a storage service against the contract of
  `AshStorage.Service`.

      defmodule MyApp.Storage.MyServiceTest do
        use AshStorage.Service.Conformance,
          service: {MyApp.Storage.MyService, bucket: "test"},
          tags: [:integration],
          fetch: &MyApp.TestHelpers.http_get/1
      end

  `use` makes the module an `ExUnit.Case` with one test per check. A check
  that needs a capability the service does not grant passes without
  running.

  ## Options

  - `:service` - (required) the definition, `{module, options}`, or a
    function that returns one, called in each test. A function of one
    argument receives the test's context, so it can use a root or a
    bucket that `setup` made:

        use AshStorage.Service.Conformance,
          tags: [:tmp_dir],
          service: fn %{tmp_dir: root} -> {MyApp.Storage.MyService, root: root} end

  - `:fetch` - a function that takes a URL and returns
    `{:ok, %{status: status, headers: [{name, value}], body: body}}`. With
    it, the URL check fetches each URL it is given and compares the body,
    and for a service that grants `:url_disposition` the
    `content-disposition` and `content-type` headers. Without it, the URL
    check looks at the shape of the result only.
  - `:send` - a function `(target, body) -> {:ok, status} | {:error, term}`
    that sends `body` to an `AshStorage.DirectUpload.Target` as a client
    would: in one `PUT` with the target's headers, or for a `:post` target
    as a `multipart/form-data` form of its fields with the file last. With
    it, the direct-upload check sends to the targets it gets; without it,
    it looks at their shape only.
  - `:binds` - what the service's targets hold a client to, with `:send`:
    a list of `:byte_size`, `:content_type` and `:checksum`. Default: `[]`.
  - `:verifies_in_transit` - `false` for a service that cannot verify a
    source's checksum against its bytes while it stores them; the check
    that it refuses a source whose checksum does not match is then left
    out. Default: `true`.
  - `:async` - whether the module's tests run concurrently with other
    modules (default: `false`).
  - `:tags` - module tags, such as `[:integration]` to leave the suite out
    of a plain `mix test`.
  - `:name` and `:blob_resource` - put into the context, for a service
    that resolves other services by name, such as
    `AshStorage.Service.Mirror`.

  ## What it checks

  Every check that stores a file or asks for a URL or an upload target
  does so for keys that contain a `/`, a space and text outside ASCII:

  - `capabilities/1` returns known names, and the optional callbacks exist
    for what it grants;
  - an upload then a stream gives the bytes back, for an empty file, a
    small one and one of several chunks, and the stream yields binaries;
  - the upload's result holds a `:state` map or nothing, the state
    survives JSON, and the file is readable with it;
  - `head/2` reports the size, a checksum of the bytes in a known
    algorithm or none, and a content type or none;
  - an upload of a source whose checksum is not the one of its bytes is
    refused with `AshStorage.Error.ChecksumMismatch` and leaves nothing
    behind, unless `verifies_in_transit: false`;
  - a missing key is `AshStorage.Error.NotFound` from `stream/3` and
    `head/2`, and `:ok` from `delete/2`;
  - `delete/2` returns `:ok` and removes the file, and a second delete is
    `:ok`;
  - with `:range`: the first bytes, a middle, the rest, and nothing past
    the end;
  - with `:url`: `{:ok, url}` for no URL options and for each disposition,
    and with `:fetch` the bytes behind it, and with `:url_disposition` the
    disposition and content type of the response;
  - with `:direct_upload`: an `AshStorage.DirectUpload.Target` with a URL,
    a method of `:put` or `:post`, maps of strings, an `:expires_at` that
    is a `DateTime` or `nil`, and a known `:checksum_algorithm` or `nil`.
    Without `:send` nothing is sent to the target. With it, five bytes
    are sent to a target prepared for them with a declared content type,
    the send succeeds (a status below 400), `head/2` reports their size
    and no `:mismatch`, and `stream/3` gives them back. Then, for each entry of `:binds`,
    a target is prepared and sent what it does not take, and the send
    must be refused (a status of 400 or above) with nothing stored under
    the key: one byte more for `:byte_size`; the target's `content-type`
    header, or the form's `Content-Type` field, changed to another type
    for `:content_type`; other bytes of the same size for `:checksum`,
    prepared with a declared SHA-256, or an MD5 when the target names no
    SHA-256.

  Every later call for a file that a check uploaded gets, in `ctx.state`,
  the state its upload returned, after a round trip through JSON, as the
  library hands it on. A missing key is asked for without a state, so a
  service that needs its state to read must still answer `NotFound` for a
  key it does not hold. A service that grants `:serve_by_key` is read back
  without its state in the round-trip check, as the serving plugs read
  it.

  An error result must be one of the structs of `AshStorage.Error`; any
  other is a failure. The checks clean up the files they write. They
  call nothing of ExUnit and return `:ok`, `{:skip, reason}` or
  `{:error, description}`.
  """

  alias AshStorage.Service.{Context, Source, UrlOptions}

  @errors [
    AshStorage.Error.NotFound,
    AshStorage.Error.Denied,
    AshStorage.Error.Unavailable,
    AshStorage.Error.Invalid,
    AshStorage.Error.ChecksumMismatch,
    AshStorage.Error.Unsupported,
    AshStorage.Error.UnknownService
  ]

  # Keys with a `/`, a space and text outside ASCII
  @keys ["conformance/a b/#{"été"}.txt", "conformance/plain.bin"]

  @checks [
    capabilities: "capabilities/1 grants known names, with the callbacks for them",
    round_trip: "upload then stream gives the bytes back, as binaries",
    state: "upload/3 returns a state or none; the state survives JSON and reads with it",
    head: "head/2 reports the stored size, a checksum of the bytes or none, and a content type",
    transit:
      "upload/3 refuses a source whose checksum does not match its bytes, and stores nothing",
    missing: "a missing key is NotFound from stream/3 and head/2, and :ok from delete/2",
    delete: "delete/2 removes the file, and a second delete is :ok",
    direct_upload:
      "direct_upload/3 returns a target with a URL, a method and string headers, " <>
        "and with :send the target takes the declared bytes and refuses what it binds",
    url: "url/3 returns a URL for no options and for each disposition",
    range:
      "stream/3 with :range gives the first bytes, a middle, the rest, and nothing past the end"
  ]

  @options [
    :service,
    :fetch,
    :send,
    :binds,
    :verifies_in_transit,
    :async,
    :tags,
    :name,
    :blob_resource
  ]

  @binds [:byte_size, :content_type, :checksum]

  defmacro __using__(opts) do
    case Keyword.keys(opts) -- @options do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "unknown options for AshStorage.Service.Conformance: #{inspect(unknown)}"
    end

    unless Keyword.has_key?(opts, :service) do
      raise ArgumentError, "AshStorage.Service.Conformance needs a `:service` option"
    end

    case Keyword.get(opts, :binds, []) do
      binds when is_list(binds) ->
        case binds -- @binds do
          [] ->
            :ok

          unknown ->
            raise ArgumentError,
                  "unknown :binds for AshStorage.Service.Conformance: #{inspect(unknown)}; " <>
                    "it takes #{inspect(@binds)}"
        end

      other ->
        raise ArgumentError,
              ":binds of AshStorage.Service.Conformance must be a list, got: #{inspect(other)}"
    end

    quote do
      use ExUnit.Case, async: Keyword.get(unquote(opts), :async, false)

      for tag <- Keyword.get(unquote(opts), :tags, []), do: @moduletag(tag)

      # The options, as a function: a definition or `:fetch` can be a
      # function, which an attribute cannot hold
      def __conformance_opts__, do: unquote(opts)

      for {check, title} <- unquote(@checks) do
        @check check
        test "conformance: #{title}", context do
          case AshStorage.Service.Conformance.run(@check, __conformance_opts__(), context) do
            :ok -> :ok
            {:skip, _reason} -> :ok
            {:error, description} -> flunk(description)
          end
        end
      end
    end
  end

  @doc false
  # The checks, as `{name, title}`
  def checks, do: @checks

  @doc false
  # Runs one check with the options of `use`
  def run(check, opts, context \\ %{}) do
    {module, service_opts} =
      case Keyword.fetch!(opts, :service) do
        fun when is_function(fun, 0) -> fun.()
        fun when is_function(fun, 1) -> fun.(context)
        definition -> definition
      end

    ctx =
      Context.new(service_opts,
        service: Keyword.get(opts, :name),
        blob_resource: Keyword.get(opts, :blob_resource)
      )

    case check do
      :transit ->
        transit(module, ctx, Keyword.get(opts, :verifies_in_transit, true))

      :url ->
        url(module, ctx, Keyword.get(opts, :fetch))

      :direct_upload ->
        direct_upload(module, ctx, Keyword.get(opts, :send), Keyword.get(opts, :binds, []))

      check ->
        apply(__MODULE__, check, [module, ctx])
    end
  end

  @doc false
  def capabilities(module, ctx) do
    granted = module.capabilities(ctx)
    known = AshStorage.Service.known_capabilities()

    cond do
      not is_list(granted) ->
        {:error, "capabilities/1 returned #{inspect(granted)}, not a list"}

      (unknown = Enum.reject(granted, &(&1 in known))) != [] ->
        {:error, "capabilities/1 grants unknown names: #{inspect(unknown)}"}

      :direct_upload in granted and not function_exported?(module, :direct_upload, 3) ->
        {:error, "grants :direct_upload without direct_upload/3"}

      :url in granted and not function_exported?(module, :url, 3) ->
        {:error, "grants :url without url/3"}

      true ->
        :ok
    end
  end

  @doc false
  def round_trip(module, ctx) do
    bodies = ["", "small", :binary.copy("0123456789abcdef", 16_384)]
    by_key? = :serve_by_key in module.capabilities(ctx)

    all(for(key <- @keys, body <- bodies, do: {key, body}), fn {key, body} ->
      with {:ok, ctx} <- stored(module.upload(key, Source.new(body), ctx), ctx),
           {:ok, chunks} <- read_back(module, key, ctx, by_key?) do
        _ = module.delete(key, ctx)

        cond do
          not Enum.all?(chunks, &is_binary/1) ->
            {:error, "stream/3 of #{inspect(key)} yielded something other than binaries"}

          IO.iodata_to_binary(chunks) != body ->
            {:error, "stream/3 of #{inspect(key)} gave other bytes than were uploaded"}

          true ->
            :ok
        end
      end
    end)
  end

  @doc false
  def state(module, ctx) do
    all(@keys, fn key ->
      case module.upload(key, Source.new("stateful"), ctx) do
        {:ok, result} when is_map(result) and not is_struct(result) ->
          with :ok <- state_shape(result),
               state = result |> Map.get(:state) |> json_round_trip(),
               {:ok, chunks} <- read(module, key, %{ctx | state: state}, []) do
            _ = module.delete(key, %{ctx | state: state})

            if IO.iodata_to_binary(chunks) == "stateful",
              do: :ok,
              else: {:error, "stream/3 with the state gave other bytes than were uploaded"}
          end

        other ->
          result(other, :upload)
          |> then(&if &1 == :ok, do: {:error, "upload/3 returned #{inspect(other)}"}, else: &1)
      end
    end)
  end

  defp state_shape(result) do
    cond do
      Map.keys(result) -- [:state] != [] ->
        {:error,
         "upload/3 returned keys besides :state: #{inspect(Map.keys(result) -- [:state])}"}

      not (is_nil(result[:state]) or (is_map(result[:state]) and not is_struct(result[:state]))) ->
        {:error, "upload/3 returned a :state that is not a map"}

      result[:state] != json_round_trip(result[:state]) ->
        {:error, "the :state of upload/3 does not survive JSON: #{inspect(result[:state])}"}

      true ->
        :ok
    end
  end

  # A service that grants :serve_by_key is read without its state, as the
  # serving plugs read it: they have a key and no row
  defp read_back(module, key, ctx, false), do: read(module, key, ctx, [])

  defp read_back(module, key, ctx, true) do
    case read(module, key, %{ctx | state: nil}, []) do
      {:ok, _} = ok ->
        ok

      {:error, description} ->
        _ = module.delete(key, ctx)

        {:error,
         "#{description}; it grants :serve_by_key, so it must read a file " <>
           "without its state"}
    end
  end

  # The context for the calls on a file after its upload: with the state the
  # upload returned, as it comes back from the database
  defp stored(result, ctx) do
    with :ok <- result(result, :upload), do: {:ok, %{ctx | state: returned_state(result)}}
  end

  defp returned_state({:ok, %{state: state}}) when is_map(state) and not is_struct(state) do
    case Jason.encode(state) do
      {:ok, json} -> Jason.decode!(json)
      {:error, _} -> state
    end
  end

  defp returned_state(_result), do: nil

  defp json_round_trip(nil), do: nil
  defp json_round_trip(state), do: state |> Jason.encode!() |> Jason.decode!()

  @doc false
  def head(module, ctx) do
    all(@keys, fn key ->
      with {:ok, ctx} <- stored(module.upload(key, Source.new("twelve bytes"), ctx), ctx),
           {:ok, info} <- module.head(key, ctx) |> error_check(:head) do
        _ = module.delete(key, ctx)

        if head_shape?(info, "twelve bytes"),
          do: :ok,
          else: {:error, "head/2 of #{inspect(key)} reported #{inspect(info)}"}
      end
    end)
  end

  defp head_shape?(%{byte_size: size, checksum: checksum, content_type: type} = head, data)
       when map_size(head) == 3 do
    size == byte_size(data) and (is_nil(type) or is_binary(type)) and
      case checksum do
        nil -> true
        {algorithm, base64} when algorithm in [:md5, :sha256] -> hash(algorithm, data) == base64
        _ -> false
      end
  end

  defp head_shape?(_head, _data), do: false

  # sobelow_skip ["Crypto.WeakHash"]
  defp hash(:md5, data), do: data |> :erlang.md5() |> Base.encode64()
  defp hash(:sha256, data), do: :sha256 |> :crypto.hash(data) |> Base.encode64()

  @doc false
  def transit(module, ctx, verifies_in_transit \\ true)

  def transit(_module, _ctx, false), do: {:skip, :verifies_in_transit}

  def transit(module, ctx, true) do
    all(@keys, fn key ->
      source = %{Source.new("changed") | checksum: {:sha256, hash(:sha256, "original")}}

      case module.upload(key, source, ctx) do
        {:error, %AshStorage.Error.ChecksumMismatch{operation: :upload}} ->
          with {:error, _} = failure <- not_found(module.head(key, ctx), :head) do
            _ = module.delete(key, ctx)
            failure
          end

        other ->
          _ = module.delete(key, ctx)
          {:error, "upload/3 of a source that does not match returned #{inspect(other)}"}
      end
    end)
  end

  @doc false
  def missing(module, ctx) do
    key = "conformance/missing-#{System.unique_integer([:positive])}"

    with :ok <- not_found(module.stream(key, ctx, []), :stream),
         :ok <- not_found(module.head(key, ctx), :head) do
      deleted(module.delete(key, ctx))
    end
  end

  @doc false
  def delete(module, ctx) do
    all(@keys, fn key ->
      with {:ok, ctx} <- stored(module.upload(key, Source.new("gone"), ctx), ctx),
           :ok <- deleted(module.delete(key, ctx)),
           :ok <- not_found(module.stream(key, ctx, []), :stream) do
        deleted(module.delete(key, ctx))
      end
    end)
  end

  # The chunks of a whole read, or the error, an exception raised in the
  # middle of the read included
  defp read(module, key, ctx, opts) do
    with {:ok, enumerable} <- module.stream(key, ctx, opts) |> error_check(:stream) do
      try do
        {:ok, Enum.to_list(enumerable)}
      rescue
        error -> {:error, "stream/3 of #{inspect(key)} raised #{inspect(error)}"}
      end
    end
  end

  @doc false
  def range(module, ctx) do
    if :range in module.capabilities(ctx) do
      body = "0123456789"

      ranges = [
        {{0, 3}, "0123"},
        {{4, 6}, "456"},
        {{7, nil}, "789"},
        {{8, 20}, "89"},
        {{10, nil}, ""},
        {{12, 14}, ""}
      ]

      all(@keys, fn key ->
        with {:ok, ctx} <- stored(module.upload(key, Source.new(body), ctx), ctx) do
          result =
            Enum.reduce_while(ranges, :ok, fn {range, expected}, :ok ->
              case read(module, key, ctx, range: range) do
                {:ok, chunks} ->
                  if IO.iodata_to_binary(chunks) == expected,
                    do: {:cont, :ok},
                    else:
                      {:halt,
                       {:error,
                        "stream/3 of #{inspect(key)} with range #{inspect(range)} gave " <>
                          "#{inspect(IO.iodata_to_binary(chunks))}, not #{inspect(expected)}"}}

                error ->
                  {:halt, error}
              end
            end)

          _ = module.delete(key, ctx)
          result
        end
      end)
    else
      {:skip, :range}
    end
  end

  defp string_map?(map),
    do: is_map(map) and Enum.all?(map, fn {k, v} -> is_binary(k) and is_binary(v) end)

  @doc false
  def direct_upload(module, ctx, send \\ nil, binds \\ []) do
    if :direct_upload in module.capabilities(ctx) do
      request = %AshStorage.DirectUpload.Request{
        filename: "direct.txt",
        content_type: "text/plain",
        byte_size: 5,
        checksum: {:md5, hash(:md5, "hello")},
        expires_in: 900
      }

      with :ok <- all(@keys, &target(module, ctx, &1, request)) do
        sent(module, ctx, send, binds)
      end
    else
      {:skip, :direct_upload}
    end
  end

  defp sent(_module, _ctx, nil, _binds), do: :ok

  defp sent(module, ctx, send, binds) do
    all(@keys, fn key ->
      with :ok <- taken(module, ctx, send, key) do
        all(binds, &refused(module, ctx, send, key, &1))
      end
    end)
  end

  @direct_request %AshStorage.DirectUpload.Request{
    filename: "direct.txt",
    content_type: "text/plain",
    byte_size: 5,
    expires_in: 900
  }

  # The declared bytes, sent as declared, are stored
  defp taken(module, ctx, send, key) do
    with {:ok, target} <- prepare(module, ctx, key, @direct_request) do
      result =
        case send.(target, "hello") do
          {:ok, status} when is_integer(status) and status < 400 ->
            with {:ok, head} <- module.head(key, ctx) |> error_check(:head),
                 {:ok, chunks} <- read(module, key, ctx, []) do
              cond do
                head.byte_size != 5 ->
                  {:error, "head/2 of a direct upload of 5 bytes reported #{inspect(head)}"}

                Map.has_key?(head, :mismatch) ->
                  {:error,
                   "head/2 reports a mismatch for the declared bytes sent as declared, " <>
                     "so the attach would refuse every direct upload: #{inspect(head)}"}

                IO.iodata_to_binary(chunks) != "hello" ->
                  {:error, "stream/3 of a direct upload gave other bytes than were sent"}

                true ->
                  :ok
              end
            end

          other ->
            {:error,
             "sending the declared bytes to the target of #{inspect(key)} " <>
               "returned #{inspect(other)}"}
        end

      _ = module.delete(key, ctx)
      result
    end
  end

  # What the target does not take is refused, and nothing is stored
  defp refused(module, ctx, send, key, bind) do
    with {:ok, target, body} <- refusable(module, ctx, key, bind) do
      result =
        case send.(target, body) do
          {:ok, status} when is_integer(status) and status >= 400 ->
            with {:error, _} = failure <- not_found(module.head(key, ctx), :head) do
              failure
            end

          other ->
            {:error,
             "the service claims to bind #{inspect(bind)}, and sending what the target " <>
               "does not take returned #{inspect(other)}"}
        end

      _ = module.delete(key, ctx)
      result
    end
  end

  defp refusable(module, ctx, key, :byte_size) do
    with {:ok, target} <- prepare(module, ctx, key, @direct_request),
         do: {:ok, target, "hello!"}
  end

  defp refusable(module, ctx, key, :content_type) do
    with {:ok, target} <- prepare(module, ctx, key, @direct_request) do
      case other_type(target) do
        {:ok, target} ->
          {:ok, target, "hello"}

        :error ->
          {:error,
           "the service claims to bind :content_type, and its target names no content type"}
      end
    end
  end

  defp refusable(module, ctx, key, :checksum) do
    sha256 = %{@direct_request | checksum: {:sha256, hash(:sha256, "hello")}}
    md5 = %{@direct_request | checksum: {:md5, hash(:md5, "hello")}}

    with {:ok, target} <- prepare(module, ctx, key, sha256) do
      case target.checksum_algorithm do
        :sha256 ->
          {:ok, target, "jello"}

        _ ->
          with {:ok, target} <- prepare(module, ctx, key, md5) do
            if target.checksum_algorithm == :md5,
              do: {:ok, target, "jello"},
              else:
                {:error,
                 "the service claims to bind :checksum, and its target names neither a " <>
                   "declared SHA-256 nor a declared MD5"}
          end
      end
    end
  end

  defp prepare(module, ctx, key, request) do
    case module.direct_upload(key, ctx, request) |> error_check(:direct_upload) do
      {:ok, %AshStorage.DirectUpload.Target{} = target} -> {:ok, target}
      {:error, _} = error -> error
      other -> {:error, "direct_upload/3 returned #{inspect(other)}"}
    end
  end

  # The target with another content type in place of the declared one
  defp other_type(%{method: :post, fields: fields} = target) do
    with {:ok, name} <- type_name(fields),
         do: {:ok, %{target | fields: Map.put(fields, name, "application/x-other")}}
  end

  defp other_type(%{headers: headers} = target) do
    with {:ok, name} <- type_name(headers),
         do: {:ok, %{target | headers: Map.put(headers, name, "application/x-other")}}
  end

  defp type_name(map) do
    case Enum.find(Map.keys(map), &(String.downcase(&1) == "content-type")) do
      nil -> :error
      name -> {:ok, name}
    end
  end

  defp target(module, ctx, key, request) do
    case module.direct_upload(key, ctx, request) |> error_check(:direct_upload) do
      {:ok, %AshStorage.DirectUpload.Target{url: url, method: method} = target}
      when is_binary(url) and method in [:put, :post] ->
        target_fields(target)

      {:ok, other} ->
        {:error,
         "direct_upload/3 returned #{inspect(other)}, not an " <>
           "AshStorage.DirectUpload.Target with a URL and a method of :put or :post"}

      {:error, _} = error ->
        error
    end
  end

  defp target_fields(target) do
    cond do
      not (string_map?(target.headers) and string_map?(target.fields)) ->
        {:error, "direct_upload/3 returned headers or fields that are not maps of strings"}

      not (is_nil(target.expires_at) or is_struct(target.expires_at, DateTime)) ->
        {:error, "direct_upload/3 returned an :expires_at of #{inspect(target.expires_at)}"}

      target.checksum_algorithm not in [nil, :md5, :sha256] ->
        {:error,
         "direct_upload/3 returned a :checksum_algorithm of " <>
           inspect(target.checksum_algorithm)}

      true ->
        :ok
    end
  end

  @url_options [
    %UrlOptions{},
    %UrlOptions{disposition: :attachment, filename: "a b.txt"},
    %UrlOptions{disposition: :inline, filename: "a.txt", content_type: "text/plain"}
  ]

  @doc false
  def url(module, ctx, fetch \\ nil) do
    granted = module.capabilities(ctx)

    cond do
      :url not in granted ->
        {:skip, :url}

      is_nil(fetch) ->
        all(for(key <- @keys, options <- @url_options, do: {key, options}), fn {key, options} ->
          with {:ok, _url} <- url_shape(module, ctx, key, options), do: :ok
        end)

      true ->
        all(@keys, &fetched_urls(module, ctx, &1, fetch, :url_disposition in granted))
    end
  end

  defp fetched_urls(module, ctx, key, fetch, headers?) do
    body = "url body"

    with {:ok, ctx} <- stored(module.upload(key, Source.new(body), ctx), ctx) do
      result =
        all(@url_options, fn options ->
          with {:ok, url} <- url_shape(module, ctx, key, options) do
            fetched(fetch.(url), url, body, headers? && options)
          end
        end)

      _ = module.delete(key, ctx)
      result
    end
  end

  # `{:ok, url}` for a URL that is a non-empty string, else the failure
  defp url_shape(module, ctx, key, options) do
    case module.url(key, ctx, options) |> error_check(:url) do
      {:ok, url} when is_binary(url) and url != "" -> {:ok, url}
      {:error, _} = error -> error
      other -> {:error, "url/3 with #{inspect(options)} returned #{inspect(other)}"}
    end
  end

  # The URL gives the bytes, and the headers the options asked for
  defp fetched({:ok, %{status: 200, body: body, headers: headers}}, url, body, options),
    do: response_headers(Map.new(headers, fn {k, v} -> {String.downcase(k), v} end), url, options)

  defp fetched({:ok, %{status: 200}}, url, _body, _options),
    do: {:error, "the body of #{url} is not the bytes that were uploaded"}

  defp fetched({:ok, %{status: status}}, url, _body, _options),
    do: {:error, "fetching #{url} answered #{status}"}

  defp fetched(other, url, _body, _options),
    do: {:error, "fetching #{url} returned #{inspect(other)}"}

  defp response_headers(_headers, _url, false), do: :ok
  defp response_headers(_headers, _url, %UrlOptions{disposition: nil}), do: :ok

  defp response_headers(headers, url, %UrlOptions{} = options) do
    disposition = Map.get(headers, "content-disposition", "")
    content_type = Map.get(headers, "content-type", "")

    cond do
      not String.starts_with?(disposition, Atom.to_string(options.disposition)) ->
        {:error,
         "#{url} for #{inspect(options.disposition)} answered with " <>
           "content-disposition #{inspect(disposition)}"}

      options.content_type && not String.starts_with?(content_type, options.content_type) ->
        {:error,
         "#{url} answered with content-type #{inspect(content_type)}, " <>
           "not #{options.content_type}"}

      true ->
        :ok
    end
  end

  # The first failure of `fun` over `items`, else `:ok`
  defp all(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        other -> {:halt, other}
      end
    end)
  end

  # A delete answers `:ok`, which is all a purge takes for success
  defp deleted(:ok), do: :ok

  defp deleted({:error, _} = error), do: error_check(error, :delete)
  defp deleted(other), do: {:error, "delete/2 returned #{inspect(other)}, not :ok"}

  defp result(:ok, _operation), do: :ok
  defp result({:ok, _}, _operation), do: :ok
  defp result(other, operation), do: error_check(other, operation)

  defp not_found({:error, %AshStorage.Error.NotFound{}}, _operation), do: :ok

  defp not_found({:error, %struct{}} = error, operation) when struct in @errors,
    do: {:error, "#{operation} of a missing key returned #{inspect(error)}, not NotFound"}

  defp not_found({:error, _} = error, operation), do: error_check(error, operation)

  defp not_found(other, operation),
    do: {:error, "#{operation} of a missing key returned #{inspect(other)}, not NotFound"}

  # A result whose error is one of the library's structs passes through;
  # any other error is a failure of the check
  defp error_check({:error, %struct{}} = error, operation) do
    if struct in @errors,
      do: {:error, "#{operation} failed: #{inspect(error)}"},
      else: {:error, "#{operation} returned #{inspect(struct)}, not one of AshStorage.Error"}
  end

  defp error_check({:error, other}, operation),
    do: {:error, "#{operation} returned {:error, #{inspect(other)}}, not an AshStorage.Error"}

  defp error_check(result, _operation), do: result
end
