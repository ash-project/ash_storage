defmodule AshStorage.Test.ActorRequiredService do
  @moduledoc false
  # Stores a file only for the actor `:authorized`
  use AshStorage.Test.DelegatingService

  @impl true
  def upload(key, source, ctx) do
    if ctx.actor == :authorized do
      AshStorage.Service.Test.upload(key, source, ctx)
    else
      {:error, :missing_actor}
    end
  end
end
