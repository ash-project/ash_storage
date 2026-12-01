defmodule Demo.Repo.Migrations.RestrictVariantSourceDeletes do
  @moduledoc """
  Puts the foreign key from a variant to its source blob back to the default
  rule, which refuses to delete a source that still has variants. The
  migration that added the variant columns set it to ON DELETE CASCADE, which
  deleted the variants' rows behind AshStorage and left their files in the
  service. AshStorage removes a blob's variants before the blob itself.

  Written by hand: neither Demo.Blob nor its snapshot declares the rule, so
  the generator does not see it.
  """

  use Ecto.Migration

  def up do
    replace_reference(:nothing)
  end

  def down do
    replace_reference(:delete_all)
  end

  defp replace_reference(on_delete) do
    drop(constraint(:storage_blobs, "storage_blobs_variant_of_blob_id_fkey"))

    alter table(:storage_blobs) do
      modify(
        :variant_of_blob_id,
        references(:storage_blobs,
          column: :id,
          name: "storage_blobs_variant_of_blob_id_fkey",
          type: :uuid,
          prefix: "public",
          on_delete: on_delete
        )
      )
    end
  end
end
