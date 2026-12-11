defmodule AshStorage.Test.DelegatingService do
  @moduledoc false
  # A storage service that delegates every callback to `AshStorage.Service.Test`.
  # A test service `use`s it and overrides the callbacks it changes.

  defmacro __using__(_opts) do
    quote do
      use AshStorage.Service

      @impl true
      def capabilities(ctx), do: AshStorage.Service.Test.capabilities(ctx)

      @impl true
      def upload(key, source, ctx), do: AshStorage.Service.Test.upload(key, source, ctx)

      @impl true
      def stream(key, ctx, opts), do: AshStorage.Service.Test.stream(key, ctx, opts)

      @impl true
      def head(key, ctx), do: AshStorage.Service.Test.head(key, ctx)

      @impl true
      def delete(key, ctx), do: AshStorage.Service.Test.delete(key, ctx)

      @impl true
      def url(key, ctx, options), do: AshStorage.Service.Test.url(key, ctx, options)

      @impl true
      def direct_upload(key, ctx, request),
        do: AshStorage.Service.Test.direct_upload(key, ctx, request)

      defoverridable capabilities: 1,
                     upload: 3,
                     stream: 3,
                     head: 2,
                     delete: 2,
                     url: 3,
                     direct_upload: 3
    end
  end
end
