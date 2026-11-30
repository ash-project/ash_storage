defmodule AshStorage.Test.FailingDeleteService do
  @moduledoc false
  # A service that cannot delete files
  use AshStorage.Test.DelegatingService

  @impl true
  def delete(_key, _ctx), do: {:error, :delete_failed}
end
