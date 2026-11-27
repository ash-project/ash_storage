defmodule AshStorage.TestRepo.Migrations.AddAnalyzerColumnForWriteBackTests do
  @moduledoc """
  A column for the tests whose host resources receive analyzer results. Written
  by hand: the resources that use it are defined in the tests, and the
  snapshotted ones ignore it.
  """

  use Ecto.Migration

  def change do
    alter table(:posts) do
      add :line_count, :bigint
    end
  end
end
