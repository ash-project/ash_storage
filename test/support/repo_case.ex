defmodule AshStorage.RepoCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox

  # Tests that need the Postgres test database, on top of the storage case;
  # test_helper.exs excludes the tag when the database cannot be reached
  using do
    quote do
      use AshStorage.StorageCase

      @moduletag :postgres

      alias AshStorage.TestRepo
    end
  end

  setup tags do
    :ok = Sandbox.checkout(AshStorage.TestRepo)

    if !tags[:async] do
      Sandbox.mode(AshStorage.TestRepo, {:shared, self()})
    end

    :ok
  end
end
