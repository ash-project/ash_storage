defmodule AshStorage.Test.ServiceConformance do
  @moduledoc false
  # Checks that a storage service keeps the contract of `AshStorage.Service`.
  #
  #     use AshStorage.Test.ServiceConformance,
  #       service: {AshStorage.Service.Disk, root: "..."},
  #       blob_resource: MyBlob,
  #       name: :primary
  #
  # `service` is a definition, or a zero-arity function that returns one,
  # called in each test. `blob_resource` and `name` go into the context, for
  # a service that resolves other services by name. `tags` are module tags.
  #
  # Each check is a function of this module that returns `:ok`,
  # `{:skip, capability}` when the service does not grant what it needs, or
  # `{:error, description}`, and calls nothing of ExUnit.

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
    direct_upload: "direct_upload/3 returns a target with a URL, a method and string headers",
    url: "url/3 returns a URL for no options and for each disposition",
    range:
      "stream/3 with :range gives the first bytes, a middle, the rest, and nothing past the end"
  ]

  defmacro __using__(opts) do
    quote do
      use ExUnit.Case, async: Keyword.get(unquote(opts), :async, false)

      import AshStorage.Test.Helpers, only: [source: 1]

      for tag <- Keyword.get(unquote(opts), :tags, []), do: @moduletag(tag)

      # The options, as a function: a definition can be a function, which an
      # attribute cannot hold
      def __conformance_opts__, do: unquote(opts)

      for {check, title} <- unquote(@checks) do
        @check check
        test "conformance: #{title}" do
          case AshStorage.Test.ServiceConformance.run(@check, __conformance_opts__()) do
            :ok -> :ok
            {:skip, _capability} -> :ok
            {:error, description} -> flunk(description)
          end
        end
      end
    end
  end

  @doc false
  def run(check, opts) do
    {module, service_opts} =
      case Keyword.fetch!(opts, :service) do
        fun when is_function(fun, 0) -> fun.()
        definition -> definition
      end

    ctx =
      Context.new(service_opts,
        service: Keyword.get(opts, :name),
        blob_resource: Keyword.get(opts, :blob_resource)
      )

    apply(__MODULE__, check, [module, ctx])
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

    all(for(key <- @keys, body <- bodies, do: {key, body}), fn {key, body} ->
      with :ok <- result(module.upload(key, Source.new(body), ctx), :upload),
           {:ok, chunks} <- read(module, key, ctx, []) do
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

  defp json_round_trip(nil), do: nil
  defp json_round_trip(state), do: state |> Jason.encode!() |> Jason.decode!()

  @doc false
  def head(module, ctx) do
    all(@keys, fn key ->
      with :ok <- result(module.upload(key, Source.new("twelve bytes"), ctx), :upload),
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

  defp hash(algorithm, data), do: algorithm |> :crypto.hash(data) |> Base.encode64()

  @doc false
  def transit(module, ctx) do
    if :logical_checksum in module.capabilities(ctx) do
      all(@keys, fn key ->
        source = %{Source.new("changed") | checksum: {:sha256, hash(:sha256, "original")}}

        case module.upload(key, source, ctx) do
          {:error, %AshStorage.Error.ChecksumMismatch{operation: :upload}} ->
            not_found(module.head(key, ctx), :head)

          other ->
            _ = module.delete(key, ctx)
            {:error, "upload/3 of a source that does not match returned #{inspect(other)}"}
        end
      end)
    else
      {:skip, :logical_checksum}
    end
  end

  @doc false
  def missing(module, ctx) do
    key = "conformance/missing-#{System.unique_integer([:positive])}"

    with :ok <- not_found(module.stream(key, ctx, []), :stream),
         :ok <- not_found(module.head(key, ctx), :head) do
      result(module.delete(key, ctx), :delete)
    end
  end

  @doc false
  def delete(module, ctx) do
    all(@keys, fn key ->
      with :ok <- result(module.upload(key, Source.new("gone"), ctx), :upload),
           :ok <- result(module.delete(key, ctx), :delete),
           :ok <- not_found(module.stream(key, ctx, []), :stream) do
        result(module.delete(key, ctx), :delete)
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
        with :ok <- result(module.upload(key, Source.new(body), ctx), :upload) do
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
  def direct_upload(module, ctx) do
    if :direct_upload in module.capabilities(ctx) do
      request = %AshStorage.DirectUpload.Request{
        filename: "direct.txt",
        content_type: "text/plain",
        byte_size: 5,
        checksum: {:md5, Base.encode64(:erlang.md5("hello"))}
      }

      case module.direct_upload("conformance/direct.txt", ctx, request)
           |> error_check(:direct_upload) do
        {:ok, %AshStorage.DirectUpload.Target{url: url, method: method} = target}
        when is_binary(url) and method in [:put, :post] ->
          if string_map?(target.headers) and string_map?(target.fields) and
               (is_nil(target.expires_at) or is_struct(target.expires_at, DateTime)) and
               target.checksum_algorithm in [nil, :md5, :sha256],
             do: :ok,
             else: {:error, "direct_upload/3 returned a target #{inspect(target)}"}

        {:ok, other} ->
          {:error,
           "direct_upload/3 returned #{inspect(other)}, not an " <>
             "AshStorage.DirectUpload.Target with a URL and a method of :put or :post"}

        {:error, _} = error ->
          error
      end
    else
      {:skip, :direct_upload}
    end
  end

  @doc false
  def url(module, ctx) do
    if :url in module.capabilities(ctx) do
      all(
        [
          %UrlOptions{},
          %UrlOptions{disposition: :attachment, filename: "a b.txt"},
          %UrlOptions{disposition: :inline, filename: "a.txt", content_type: "text/plain"}
        ],
        fn options ->
          case module.url("conformance/url.txt", ctx, options) |> error_check(:url) do
            {:ok, url} when is_binary(url) and url != "" -> :ok
            {:error, _} = error -> error
            other -> {:error, "url/3 with #{inspect(options)} returned #{inspect(other)}"}
          end
        end
      )
    else
      {:skip, :url}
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

  defp result(:ok, _operation), do: :ok
  defp result({:ok, _}, _operation), do: :ok
  defp result(other, operation), do: error_check(other, operation)

  defp not_found({:error, %AshStorage.Error.NotFound{}}, _operation), do: :ok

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
