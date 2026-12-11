defmodule AshStorage.Test.RefusingUploadService do
  @moduledoc false
  # The test service, except that `upload/3` refuses the content "REFUSE",
  # stores "RAISE" and then raises, and stores "NONAME" and returns a `nil`
  # filename, which the blob row does not take.
  # A process with `:hold_delete` set to a test's pid tells it of each
  # delete, `{:deleting, pid}`, and waits for `:go` first.
  # A test that calls `watch_missing_deletes/0` receives
  # `{:missing_delete, key}` for each delete of a key with no file.
  use AshStorage.Test.DelegatingService

  @watcher {__MODULE__, :watcher}

  @impl true
  def upload(key, data, ctx) do
    case IO.iodata_to_binary(data) do
      "REFUSE" ->
        {:error, %AshStorage.Error.Denied{operation: :upload, key: key, reason: 403}}

      "RAISE" ->
        :ok = AshStorage.Service.Test.upload(key, data, ctx)
        raise "the upload raised"

      "NONAME" ->
        :ok = AshStorage.Service.Test.upload(key, data, ctx)
        {:ok, %{filename: nil}}

      _ ->
        AshStorage.Service.Test.upload(key, data, ctx)
    end
  end

  @impl true
  def delete(key, ctx) do
    if test = Process.get(:hold_delete) do
      send(test, {:deleting, self()})

      receive do
        :go -> :ok
      end
    end

    with pid when is_pid(pid) <- :persistent_term.get(@watcher, nil),
         false <- AshStorage.Service.Test.exists?(key, ctx.service_opts) do
      send(pid, {:missing_delete, key})
    end

    AshStorage.Service.Test.delete(key, ctx)
  end

  def watch_missing_deletes do
    :persistent_term.put(@watcher, self())
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase(@watcher) end)
  end
end
