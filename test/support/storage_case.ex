defmodule AshStorage.StorageCase do
  @moduledoc false
  # A test that stores files in the test service: it starts with an empty
  # store and gets a temporary directory, `tmp_dir` in the context (the one of
  # `@tag :tmp_dir` when the test has the tag), removed after it.
  # The helpers are in `AshStorage.Test.Helpers`.
  use ExUnit.CaseTemplate

  setup tags do
    AshStorage.Service.Test.reset!()

    tmp_dir =
      case tags[:tmp_dir] do
        dir when is_binary(dir) ->
          dir

        _ ->
          dir =
            Path.join(System.tmp_dir!(), "ash_storage_test_#{System.unique_integer([:positive])}")

          File.mkdir_p!(dir)
          on_exit(fn -> File.rm_rf!(dir) end)
          dir
      end

    Process.put(:ash_storage_tmp_dir, tmp_dir)
    %{tmp_dir: tmp_dir}
  end
end
