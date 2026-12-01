defmodule AshStorage.Test.DelegatingService do
  @moduledoc false
  # A storage service that delegates every callback to `AshStorage.Service.Test`.
  # A test service `use`s it and overrides the callbacks it changes. With
  # `head: false` it has no `head/2`, for a service that cannot report on an
  # object.

  defmacro __using__(opts) do
    head =
      if Keyword.get(opts, :head, true) do
        quote do
          @impl true
          def head(key, ctx), do: AshStorage.Service.Test.head(key, ctx)

          defoverridable head: 2
        end
      end

    quote do
      @behaviour AshStorage.Service

      @impl true
      def upload(key, data, ctx), do: AshStorage.Service.Test.upload(key, data, ctx)

      @impl true
      def download(key, ctx), do: AshStorage.Service.Test.download(key, ctx)

      @impl true
      def delete(key, ctx), do: AshStorage.Service.Test.delete(key, ctx)

      @impl true
      def exists?(key, ctx), do: AshStorage.Service.Test.exists?(key, ctx)

      @impl true
      def url(key, ctx), do: AshStorage.Service.Test.url(key, ctx)

      @impl true
      def direct_upload(key, ctx), do: AshStorage.Service.Test.direct_upload(key, ctx)

      defoverridable upload: 3, download: 2, delete: 2, exists?: 2, url: 2, direct_upload: 2

      unquote(head)
    end
  end
end
