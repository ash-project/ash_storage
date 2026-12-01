defmodule AshStorage.Test.ExtraAttrsService do
  @moduledoc false
  # Returns extra blob attributes from upload/3, to verify the path that merges
  # them into the blob.
  use AshStorage.Test.DelegatingService

  @impl true
  def upload(key, data, ctx) do
    case AshStorage.Service.Test.upload(key, data, ctx) do
      :ok -> {:ok, %{metadata: %{"injected" => "from_service", "key" => key}}}
    end
  end
end
