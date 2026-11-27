defmodule AshStorage.TestRepo.Migrations.AddOrgIdForTenantTests do
  @moduledoc """
  A tenant column for the tests that run blob, attachment and host resources
  with attribute multitenancy over these tables. Written by hand: the
  resources that use it are defined in the tests, and the snapshotted ones
  ignore it.
  """

  use Ecto.Migration

  def change do
    for table <- [:posts, :storage_blobs, :storage_attachments] do
      alter table(table) do
        add :org_id, :text
      end
    end
  end
end
