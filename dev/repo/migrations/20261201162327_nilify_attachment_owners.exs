defmodule Demo.Repo.Migrations.NilifyAttachmentOwners do
  @moduledoc """
  Sets the owner foreign keys of storage_attachments to ON DELETE SET NULL,
  which is what Demo.Attachment declares. With ON DELETE CASCADE the rows were
  gone before AshStorage could destroy them, so destroying a post or page
  that had attachments failed with a stale record error.
  """

  use Ecto.Migration

  def up do
    replace_references(:nilify_all)
  end

  def down do
    replace_references(:delete_all)
  end

  defp replace_references(on_delete) do
    drop(constraint(:storage_attachments, "storage_attachments_page_id_fkey"))

    drop(constraint(:storage_attachments, "storage_attachments_post_id_fkey"))

    alter table(:storage_attachments) do
      modify(
        :post_id,
        references(:posts,
          column: :id,
          name: "storage_attachments_post_id_fkey",
          type: :uuid,
          prefix: "public",
          on_delete: on_delete
        )
      )

      modify(
        :page_id,
        references(:pages,
          column: :id,
          name: "storage_attachments_page_id_fkey",
          type: :uuid,
          prefix: "public",
          on_delete: on_delete
        )
      )
    end
  end
end
