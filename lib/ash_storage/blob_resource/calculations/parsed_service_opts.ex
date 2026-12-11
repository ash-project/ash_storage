defmodule AshStorage.BlobResource.Calculations.ParsedServiceOpts do
  @moduledoc false
  # A blob's service options are no longer stored: the service its row names
  # is resolved by name, with the options its definition has now. No row has
  # options to give back.
  use Ash.Resource.Calculation

  @impl true
  def load(_query, _opts, _context), do: []

  @impl true
  def calculate(records, _opts, _context), do: Enum.map(records, fn _record -> [] end)
end
