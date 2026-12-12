defmodule AshStorage.Test.FailingDeleteService do
  @moduledoc false
  # A service that cannot delete files
  use AshStorage.Test.DelegatingService

  @impl true
  def delete(key, _ctx),
    do: {:error, %AshStorage.Error.Unavailable{operation: :delete, key: key, reason: 503}}
end
