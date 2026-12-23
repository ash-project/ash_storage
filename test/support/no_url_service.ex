defmodule AshStorage.Test.NoUrlService do
  @moduledoc false
  # Stores as `AshStorage.Service.Test` does, and gives no URLs
  use AshStorage.Test.DelegatingService

  @impl true
  def capabilities(_ctx), do: [:logical_checksum, :range]
end
