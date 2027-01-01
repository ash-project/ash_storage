defmodule Demo.Analyzers.FileInfo do
  @moduledoc """
  Eager analyzer that extracts basic file info: line count for text files,
  byte entropy estimate, and detected file type.
  """
  @behaviour AshStorage.Analyzer

  @impl true
  def accept?(_content_type), do: true

  @impl true
  def analyze(path, _opts) do
    stat = File.stat!(path)
    data = File.read!(path)

    result = %{
      "file_size_bytes" => stat.size,
      "md5" => :crypto.hash(:md5, data) |> Base.encode16(case: :lower)
    }

    result =
      if String.printable?(data) do
        lines = data |> String.split("\n") |> length()
        words = data |> String.split(~r/\s+/, trim: true) |> length()
        Map.merge(result, %{"line_count" => lines, "word_count" => words})
      else
        result
      end

    {:ok, result}
  end
end
