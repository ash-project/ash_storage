defmodule AshStorage.Pipeline.Temp do
  @moduledoc false
  # Temporary files that hold a stored file's bytes, for the analyzers and
  # variants that read a path. The system's temporary directory is often
  # shared by every user of the machine, so the files go into a directory
  # that only the application's user can enter.

  @directory_mode 0o700

  @doc """
  Calls `fun` with a new directory, which is removed afterwards with all it
  holds, also when `fun` raises.
  """
  @spec with_directory((Path.t() -> result)) :: result when result: term()
  # sobelow_skip ["Traversal.FileModule"]
  def with_directory(fun) do
    directory = Path.join(System.tmp_dir!(), "ash_storage_#{AshStorage.generate_key()}")
    # raises when the name is taken, so that no one else's directory is used
    File.mkdir!(directory)

    try do
      # before a file is written into it
      File.chmod!(directory, @directory_mode)
      fun.(directory)
    after
      File.rm_rf(directory)
    end
  end
end
