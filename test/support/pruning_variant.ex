defmodule AshStorage.Test.PruningVariant do
  @moduledoc false
  # Copies the source, and first prunes the blob resource that the calling
  # process put under `:prune_in_transform`, once, sending it the result as
  # `{:pruned, result}`.
  @behaviour AshStorage.Variant

  @impl true
  def accept?(_content_type), do: true

  @impl true
  def transform(source_path, dest_path, _opts, _source) do
    if blob_resource = Process.delete(:prune_in_transform) do
      send(self(), {:pruned, AshStorage.Operations.prune_variants(blob_resource)})
    end

    File.cp!(source_path, dest_path)
    {:ok, %{}}
  end
end
