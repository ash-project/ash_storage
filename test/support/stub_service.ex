defmodule AshStorage.Test.StubService do
  @moduledoc false
  # A storage service that stores nothing and gives fixed answers: uploads and
  # deletes succeed, there is no object to download or find, and URLs are
  # empty. A test `use`s it and overrides the callbacks whose answer matters.

  defmacro __using__(_opts) do
    quote do
      @behaviour AshStorage.Service

      @impl true
      def upload(_key, _data, _ctx), do: :ok

      @impl true
      def download(key, _ctx),
        do: {:error, %AshStorage.Error.NotFound{operation: :download, key: key}}

      @impl true
      def delete(_key, _ctx), do: :ok

      @impl true
      def exists?(_key, _ctx), do: {:ok, false}

      @impl true
      def url(_key, _ctx), do: ""

      defoverridable upload: 3, download: 2, delete: 2, exists?: 2, url: 2
    end
  end
end
