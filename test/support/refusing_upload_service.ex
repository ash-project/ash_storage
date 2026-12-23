defmodule AshStorage.Test.RefusingUploadService do
  @moduledoc false
  # The test service, except that `upload/3` refuses the content "REFUSE",
  # stores "RAISE", "EXIT" or "THROW" and then raises, exits or throws, and
  # stores "BARE" and returns a bare `:ok`, the result of a service written
  # for 0.x.
  # A process with `:hold_delete` set to a test's pid tells it of each
  # delete, `{:deleting, pid}`, and waits for `:go` first. One with
  # `:hold_upload` set to a test's pid stores the file, tells it
  # `{:uploaded, key, pid}`, and waits for `:go`. One with
  # `:delete_fails` set to `:exit` or `:throw` exits or throws in its next
  # delete, before it deletes anything.
  # A test that calls `watch_missing_deletes/0` receives
  # `{:missing_delete, key}` for each delete of a key with no file.
  use AshStorage.Test.DelegatingService

  @watcher {__MODULE__, :watcher}

  @impl true
  def upload(key, source, ctx) do
    case AshStorage.Service.Source.binary(source) do
      "REFUSE" ->
        {:error, %AshStorage.Error.Denied{operation: :upload, key: key, reason: 403}}

      "RAISE" ->
        {:ok, _} = AshStorage.Service.Test.upload(key, source, ctx)
        raise "the upload raised"

      "EXIT" ->
        {:ok, _} = AshStorage.Service.Test.upload(key, source, ctx)
        exit(:upload_exited)

      "THROW" ->
        {:ok, _} = AshStorage.Service.Test.upload(key, source, ctx)
        throw(:upload_threw)

      "BARE" ->
        {:ok, _} = AshStorage.Service.Test.upload(key, source, ctx)
        :ok

      _ ->
        result = AshStorage.Service.Test.upload(key, source, ctx)

        if test = Process.get(:hold_upload) do
          send(test, {:uploaded, key, self()})

          receive do
            :go -> :ok
          end
        end

        result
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

    case Process.delete(:delete_fails) do
      :exit -> exit(:delete_exited)
      :throw -> throw(:delete_threw)
      nil -> :ok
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
