defmodule AshStorage.Test.FailOnMarkerVariant do
  @moduledoc false
  @behaviour AshStorage.Variant

  @impl true
  def accept?("text/" <> _), do: true
  def accept?(_), do: false

  @impl true
  def transform(source_path, dest_path, _opts, _source) do
    content = File.read!(source_path)

    if String.contains?(content, "FAIL") do
      {:error, :transform_failed}
    else
      File.write!(dest_path, content)
      {:ok, %{}}
    end
  end
end
