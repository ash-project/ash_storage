defmodule AshStorage.Test.StubService do
  @moduledoc false
  # A storage service that stores nothing and gives fixed answers: uploads and
  # deletes succeed, there is no object to download or find, URLs are empty,
  # and it grants nothing. A test `use`s it and overrides the callbacks whose
  # answer matters.

  defmacro __using__(_opts) do
    quote do
      use AshStorage.Service

      @impl true
      def capabilities(_ctx), do: []

      @impl true
      def upload(_key, _source, _ctx), do: {:ok, %{}}

      @impl true
      def download(key, _ctx),
        do: {:error, %AshStorage.Error.NotFound{operation: :download, key: key}}

      @impl true
      def head(key, _ctx),
        do: {:error, %AshStorage.Error.NotFound{operation: :head, key: key}}

      @impl true
      def delete(_key, _ctx), do: :ok

      @impl true
      def url(_key, _ctx), do: ""

      defoverridable capabilities: 1, upload: 3, download: 2, head: 2, delete: 2, url: 2
    end
  end
end
