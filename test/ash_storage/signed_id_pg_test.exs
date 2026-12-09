defmodule AshStorage.SignedIdPgTest do
  # Signing an id for an old blob on Postgres (#110): the blob is stamped
  # when nothing references it, also inside a transaction the caller opened
  use AshStorage.RepoCase, async: false

  import AshStorage.Test.Helpers, only: [direct_upload!: 3]

  alias AshStorage.Operations
  alias AshStorage.Test.{PgBlob, PgPost}

  defp aged!(blob, hours) do
    Ash.Seed.update!(blob, %{updated_at: DateTime.add(DateTime.utc_now(), -hours * 3_600)})
  end

  defp reload(blob), do: Ash.get!(PgBlob, blob.id, action: :read_blobs)

  test "an old unattached blob is stamped, an attached one is not" do
    unattached = aged!(direct_upload!(PgPost, :cover_image, "x"), 40)

    post = Ash.create!(PgPost, %{title: "p"})
    {:ok, %{blob: attached}} = Operations.attach(post, :cover_image, "y", filename: "y.txt")
    attached = aged!(attached, 40)

    assert {:ok, _} = Operations.sign_blob_id(unattached, PgPost, :cover_image)
    assert {:ok, _} = Operations.sign_blob_id(attached, PgPost, :cover_image)

    assert DateTime.compare(reload(unattached).updated_at, unattached.updated_at) == :gt
    assert reload(attached).updated_at == attached.updated_at
  end

  test "inside a transaction the caller opened, the stamp is part of it" do
    blob = aged!(direct_upload!(PgPost, :cover_image, "x"), 40)

    assert {:error, :rolled_back} =
             AshStorage.TestRepo.transaction(fn ->
               assert {:ok, _} = Operations.sign_blob_id(blob, PgPost, :cover_image)
               assert DateTime.compare(reload(blob).updated_at, blob.updated_at) == :gt
               AshStorage.TestRepo.rollback(:rolled_back)
             end)

    assert reload(blob).updated_at == blob.updated_at
  end
end
