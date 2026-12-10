defmodule AshStorage.SignedIdPgTest do
  # Signed blob ids on Postgres (#110): signing stamps an old blob that
  # nothing references, also inside a transaction the caller opened, and an
  # attach inside one refuses an id as outside it
  use AshStorage.RepoCase, async: false

  import AshStorage.Test.Helpers, only: [direct_upload!: 3, signed_id: 3]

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

  test "an attach inside a transaction the caller opened refuses an id the same way" do
    blob = direct_upload!(PgPost, :cover_image, "x")
    post = Ash.create!(PgPost, %{title: "p"})

    for id <- [to_string(blob.id), signed_id(blob, PgPost, :report)] do
      # the refusal rolls the caller's transaction back with the changeset
      assert {:error, %Ash.Changeset{errors: [error]}} =
               AshStorage.TestRepo.transaction(fn ->
                 post
                 |> Ash.Changeset.for_update(:update_cover_image_blob, %{cover_image_blob_id: id})
                 |> Ash.update()
               end)

      assert %Ash.Error.Changes.InvalidArgument{
               field: :cover_image_blob_id,
               message: "is not a valid signed blob id"
             } = error
    end

    {:ok, {:ok, post}} =
      AshStorage.TestRepo.transaction(fn ->
        post
        |> Ash.Changeset.for_update(:update_cover_image_blob, %{
          cover_image_blob_id: signed_id(blob, PgPost, :cover_image)
        })
        |> Ash.update()
      end)

    assert Ash.load!(post, cover_image: :blob).cover_image.blob.id == blob.id
  end
end
