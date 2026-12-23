defmodule AshStorage.Test.BrokenServices do
  @moduledoc false
  # Services that each break one rule of `AshStorage.Service`, for the
  # conformance suite to fail on. Each stores as the test service does.

  alias AshStorage.Service.Test, as: Store

  defmodule NoCapabilities do
    @moduledoc false
    # Grants nothing, so that the checks that need a capability skip
    use AshStorage.Test.DelegatingService

    @impl true
    def capabilities(_ctx), do: []
  end

  defmodule UnknownGrant do
    @moduledoc false
    use AshStorage.Test.DelegatingService

    @impl true
    def capabilities(_ctx), do: [:range, :teleport]
  end

  defmodule UrlWithoutCallback do
    @moduledoc false
    # Grants :url without url/3
    use AshStorage.Service

    @impl true
    def capabilities(_ctx), do: [:url]

    @impl true
    defdelegate upload(key, source, ctx), to: Store
    @impl true
    defdelegate stream(key, ctx, opts), to: Store
    @impl true
    defdelegate head(key, ctx), to: Store
    @impl true
    defdelegate delete(key, ctx), to: Store
  end

  defmodule ChangedBytes do
    @moduledoc false
    # Reads back other bytes than were stored
    use AshStorage.Test.DelegatingService

    @impl true
    def stream(key, ctx, opts) do
      with {:ok, chunks} <- Store.stream(key, ctx, opts),
           do: {:ok, Stream.map(chunks, &String.upcase/1)}
    end
  end

  defmodule ListChunks do
    @moduledoc false
    # Yields chunks that are lists, not binaries
    use AshStorage.Test.DelegatingService

    @impl true
    def stream(key, ctx, opts) do
      with {:ok, chunks} <- Store.stream(key, ctx, opts), do: {:ok, Stream.map(chunks, &[&1])}
    end
  end

  defmodule AtomKeyedState do
    @moduledoc false
    # Returns a state that does not survive JSON
    use AshStorage.Test.DelegatingService

    @impl true
    def upload(key, source, ctx) do
      with {:ok, _} <- Store.upload(key, source, ctx), do: {:ok, %{state: %{version: 1}}}
    end
  end

  defmodule ExtraResultKey do
    @moduledoc false
    # Returns a key besides :state
    use AshStorage.Test.DelegatingService

    @impl true
    def upload(key, source, ctx) do
      with {:ok, _} <- Store.upload(key, source, ctx), do: {:ok, %{etag: "x"}}
    end
  end

  defmodule WrongSize do
    @moduledoc false
    # Reports a size the file does not have
    use AshStorage.Test.DelegatingService

    @impl true
    def head(key, ctx) do
      with {:ok, head} <- Store.head(key, ctx), do: {:ok, %{head | byte_size: head.byte_size + 1}}
    end
  end

  defmodule WrongChecksum do
    @moduledoc false
    # Reports a checksum of other bytes
    use AshStorage.Test.DelegatingService

    @impl true
    def head(key, ctx) do
      with {:ok, head} <- Store.head(key, ctx),
           do: {:ok, %{head | checksum: {:md5, Base.encode64(:erlang.md5("other"))}}}
    end
  end

  defmodule NoVerification do
    @moduledoc false
    # Stores a source whatever its checksum says
    use AshStorage.Test.DelegatingService

    @impl true
    def upload(key, source, ctx) do
      Store.upload(
        key,
        AshStorage.Service.Source.new(AshStorage.Service.Source.binary(source)),
        ctx
      )
    end
  end

  defmodule BareMissing do
    @moduledoc false
    # A missing key is an atom, not an AshStorage.Error
    use AshStorage.Test.DelegatingService

    @impl true
    def head(key, ctx) do
      case Store.head(key, ctx) do
        {:error, %AshStorage.Error.NotFound{}} -> {:error, :not_found}
        other -> other
      end
    end
  end

  defmodule KeepsDeleted do
    @moduledoc false
    # Answers :ok to a delete and keeps the file
    use AshStorage.Test.DelegatingService

    @impl true
    def delete(_key, _ctx), do: :ok
  end

  defmodule MapTarget do
    @moduledoc false
    # Returns the map a direct upload returned before
    use AshStorage.Test.DelegatingService

    @impl true
    def direct_upload(key, _ctx, _request),
      do: {:ok, %{url: "http://test.local/direct/#{key}", method: :put}}
  end

  defmodule ListHeaders do
    @moduledoc false
    # Returns a target whose headers are a list of pairs
    use AshStorage.Test.DelegatingService

    @impl true
    def direct_upload(key, ctx, request) do
      with {:ok, target} <- Store.direct_upload(key, ctx, request),
           do: {:ok, %{target | headers: Map.to_list(target.headers)}}
    end
  end

  defmodule EmptyUrl do
    @moduledoc false
    use AshStorage.Test.DelegatingService

    @impl true
    def url(_key, _ctx, _options), do: {:ok, ""}
  end

  defmodule OtherKeyUrl do
    @moduledoc false
    # Gives the URL of another key
    use AshStorage.Test.DelegatingService

    @impl true
    def url(key, ctx, options), do: Store.url(key <> ".other", ctx, options)
  end

  defmodule DropsDisposition do
    @moduledoc false
    # Grants :url_disposition and leaves the disposition out of the URL
    use AshStorage.Test.DelegatingService

    @impl true
    def url(key, ctx, _options), do: Store.url(key, ctx, %AshStorage.Service.UrlOptions{})
  end

  defmodule IgnoresRange do
    @moduledoc false
    # Grants :range and reads the whole file
    use AshStorage.Test.DelegatingService

    @impl true
    def stream(key, ctx, _opts), do: Store.stream(key, ctx, [])
  end

  defmodule LeavesRefused do
    @moduledoc false
    # Refuses a source that does not match, and stores it anyway
    use AshStorage.Test.DelegatingService

    alias AshStorage.Service.Source

    @impl true
    def upload(key, source, ctx) do
      case Store.upload(key, source, ctx) do
        {:error, %AshStorage.Error.ChecksumMismatch{}} = refused ->
          {:ok, _} = Store.upload(key, Source.new(Source.binary(source)), ctx)
          refused

        other ->
          other
      end
    end
  end

  defmodule DropsEmpty do
    @moduledoc false
    # Answers an upload of an empty file and stores nothing
    use AshStorage.Test.DelegatingService

    @impl true
    def upload(key, source, ctx) do
      if AshStorage.Service.Source.binary(source) == "",
        do: {:ok, %{}},
        else: Store.upload(key, source, ctx)
    end
  end

  defmodule UnavailableMissing do
    @moduledoc false
    # Reports a missing key as Unavailable
    use AshStorage.Test.DelegatingService

    @impl true
    def head(key, ctx) do
      case Store.head(key, ctx) do
        {:error, %AshStorage.Error.NotFound{}} ->
          {:error, %AshStorage.Error.Unavailable{operation: :head, key: key}}

        other ->
          other
      end
    end
  end

  defmodule NotFoundDelete do
    @moduledoc false
    # Answers the delete of a missing key with NotFound
    use AshStorage.Test.DelegatingService

    @impl true
    def delete(key, ctx) do
      case Store.head(key, ctx) do
        {:error, %AshStorage.Error.NotFound{}} = missing -> missing
        _ -> Store.delete(key, ctx)
      end
    end
  end

  defmodule DeleteOkTuple do
    @moduledoc false
    # Answers a delete with a tuple, which a purge does not take
    use AshStorage.Test.DelegatingService

    @impl true
    def delete(key, ctx), do: with(:ok <- Store.delete(key, ctx), do: {:ok, :deleted})
  end

  defmodule BadExpiry do
    @moduledoc false
    use AshStorage.Test.DelegatingService

    @impl true
    def direct_upload(key, ctx, request) do
      with {:ok, target} <- Store.direct_upload(key, ctx, request),
           do: {:ok, %{target | expires_at: "tomorrow"}}
    end
  end

  defmodule BadAlgorithm do
    @moduledoc false
    use AshStorage.Test.DelegatingService

    @impl true
    def direct_upload(key, ctx, request) do
      with {:ok, target} <- Store.direct_upload(key, ctx, request),
           do: {:ok, %{target | checksum_algorithm: :crc32}}
    end
  end

  defmodule DropsContentType do
    @moduledoc false
    # Grants :url_disposition and leaves the content type out of the URL
    use AshStorage.Test.DelegatingService

    @impl true
    def url(key, ctx, options), do: Store.url(key, ctx, %{options | content_type: nil})
  end

  defmodule PastEnd do
    @moduledoc false
    # Reads the whole file for a range that starts past its end
    use AshStorage.Test.DelegatingService

    @impl true
    def stream(key, ctx, opts) do
      with {:ok, %{byte_size: size}} <- Store.head(key, ctx) do
        case Keyword.get(opts, :range) do
          {first, _last} when first >= size -> Store.stream(key, ctx, [])
          _ -> Store.stream(key, ctx, opts)
        end
      end
    end
  end

  defmodule NameRecording do
    @moduledoc false
    # Tells the test process the name in its context
    use AshStorage.Test.DelegatingService

    @impl true
    def head(key, ctx) do
      send(self(), {:conformance_name, ctx.service})
      Store.head(key, ctx)
    end
  end

  defmodule PlainKeysUrl do
    @moduledoc false
    # Gives a URL for a key with a space that names the key without it
    use AshStorage.Test.DelegatingService

    @impl true
    def url(key, ctx, options), do: Store.url(String.replace(key, " ", ""), ctx, options)
  end

  defmodule PlainKeysTarget do
    @moduledoc false
    # Refuses a direct upload to a key with a space
    use AshStorage.Test.DelegatingService

    @impl true
    def direct_upload(key, ctx, request) do
      if String.contains?(key, " "),
        do: {:error, %AshStorage.Error.Invalid{operation: :direct_upload, key: key}},
        else: Store.direct_upload(key, ctx, request)
    end
  end

  defmodule ReportsMismatch do
    @moduledoc false
    # Reports every object as not of the kind its targets store
    use AshStorage.Test.DelegatingService

    @impl true
    def head(key, ctx) do
      with {:ok, head} <- Store.head(key, ctx),
           do: {:ok, Map.put(head, :mismatch, {:kind, "stored", "other"})}
    end
  end

  defmodule NeedsState do
    @moduledoc false
    # Not broken: keeps a state for each file and reads a file only with it,
    # as a service that keeps a key for each file does. A key without a file
    # is NotFound with or without the state. It does not grant :serve_by_key
    use AshStorage.Test.DelegatingService

    @impl true
    def capabilities(ctx), do: Store.capabilities(ctx) -- [:serve_by_key]

    @impl true
    def upload(key, source, ctx) do
      with {:ok, _} <- Store.upload(key, source, ctx), do: {:ok, %{state: %{"stored_as" => key}}}
    end

    @impl true
    def stream(key, ctx, opts) do
      with {:ok, _} <- Store.head(key, ctx),
           :ok <- state(key, ctx, :stream),
           do: Store.stream(key, ctx, opts)
    end

    @impl true
    def head(key, ctx) do
      with {:ok, head} <- Store.head(key, ctx),
           :ok <- state(key, ctx, :head),
           do: {:ok, head}
    end

    defp state(key, %{state: %{"stored_as" => key}}, _operation), do: :ok

    defp state(key, ctx, operation),
      do:
        {:error, %AshStorage.Error.Invalid{service: ctx.service, operation: operation, key: key}}
  end

  defmodule NeedsStateByKey do
    @moduledoc false
    # Reads a file only with its state, as NeedsState, but grants
    # :serve_by_key, which promises a read by key alone
    use AshStorage.Test.DelegatingService

    @impl true
    defdelegate upload(key, source, ctx), to: AshStorage.Test.BrokenServices.NeedsState
    @impl true
    defdelegate stream(key, ctx, opts), to: AshStorage.Test.BrokenServices.NeedsState
    @impl true
    defdelegate head(key, ctx), to: AshStorage.Test.BrokenServices.NeedsState
  end

  defmodule UntypedTarget do
    @moduledoc false
    # Returns targets that name no content type
    use AshStorage.Test.DelegatingService

    @impl true
    def direct_upload(key, ctx, request) do
      with {:ok, target} <- Store.direct_upload(key, ctx, request),
           do: {:ok, %{target | headers: Map.delete(target.headers, "content-type")}}
    end
  end
end
