defmodule AshStorage.Test.ActorPersister do
  @moduledoc false
  # Stores a map actor as its id and restores it from there
  use AshOban.ActorPersister

  @impl true
  def store(%{id: id}), do: %{"id" => id}

  @impl true
  def lookup(%{"id" => id}), do: {:ok, %{id: id}}
  def lookup(nil), do: {:ok, nil}
end
