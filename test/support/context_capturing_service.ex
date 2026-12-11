defmodule AshStorage.Test.ContextCapturingService do
  @moduledoc false
  # Records the `Context` it was called with on each `upload/3`, `stream/3`,
  # `direct_upload/3` and `url/3`, keyed by `key`, in the calling process's
  # dictionary, and the source of each `upload/3` and the URL options of each
  # `url/3`, and delegates to
  # `AshStorage.Service.Test`. Shows what a real service would see, for upload
  # paths (like eager variant generation) that run synchronously in the
  # calling process.
  use AshStorage.Test.DelegatingService

  @impl true
  def upload(key, source, ctx) do
    Process.put({__MODULE__, key}, ctx)
    Process.put({__MODULE__, :source, key}, source)
    AshStorage.Service.Test.upload(key, source, ctx)
  end

  @impl true
  def stream(key, ctx, opts) do
    Process.put({__MODULE__, :download, key}, ctx)
    AshStorage.Service.Test.stream(key, ctx, opts)
  end

  @impl true
  def url(key, ctx, options) do
    Process.put({__MODULE__, :url, key}, ctx)
    Process.put({__MODULE__, :url_options, key}, options)
    AshStorage.Service.Test.url(key, ctx, options)
  end

  @impl true
  def direct_upload(key, ctx, request) do
    Process.put({__MODULE__, :direct_upload, key}, ctx)
    AshStorage.Service.Test.direct_upload(key, ctx, request)
  end

  def captured_context(key), do: Process.get({__MODULE__, key})

  def captured_source(key), do: Process.get({__MODULE__, :source, key})

  def captured_download_context(key), do: Process.get({__MODULE__, :download, key})

  def captured_direct_upload_context(key), do: Process.get({__MODULE__, :direct_upload, key})

  def captured_url_context(key), do: Process.get({__MODULE__, :url, key})

  def captured_url_options(key), do: Process.get({__MODULE__, :url_options, key})
end
