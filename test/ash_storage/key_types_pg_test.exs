defmodule AshStorage.KeyTypesPgTest do
  # #71: a polymorphic attachment relationship in SQL, from a host keyed by a
  # `uuid` to the text column `record_id`
  use AshStorage.RepoCase, async: false

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Test.PgPolymorphicPost

  setup do
    post = Ash.create!(PgPolymorphicPost, %{title: "with"})
    other = Ash.create!(PgPolymorphicPost, %{title: "without"})

    {:ok, %{blob: blob}} =
      Operations.attach(post, :cover_image, "x", filename: "b.txt", content_type: "text/plain")

    {:ok, _} = Operations.attach(post, :documents, "1", filename: "1.txt")
    {:ok, _} = Operations.attach(post, :documents, "2", filename: "2.txt")

    %{post: post, other: other, blob: blob}
  end

  test "exists", %{post: post} do
    assert [%{id: id}] =
             PgPolymorphicPost |> Ash.Query.filter(exists(cover_image, true)) |> Ash.read!()

    assert id == post.id
  end

  test "a filter into the blob", %{post: post} do
    assert [%{id: id}] =
             PgPolymorphicPost
             |> Ash.Query.filter(cover_image.blob.filename == "b.txt")
             |> Ash.read!()

    assert id == post.id
  end

  test "a sort", %{post: post, other: other} do
    assert [first, second] =
             PgPolymorphicPost
             |> Ash.Query.sort("cover_image.name": :asc_nils_last)
             |> Ash.read!()

    assert {first.id, second.id} == {post.id, other.id}
  end

  test "an aggregate", %{post: post, other: other} do
    counts =
      PgPolymorphicPost
      |> Ash.Query.aggregate(:documents_count, :count, :documents)
      |> Ash.read!()
      |> Map.new(&{&1.id, &1.aggregates.documents_count})

    assert counts == %{post.id => 2, other.id => 0}
  end

  test "a load, with its URL", %{post: post, blob: blob} do
    loaded = Ash.load!(post, [:cover_image_url, cover_image: :blob])
    assert loaded.cover_image.blob.id == blob.id
    assert loaded.cover_image_url == "http://test.local/storage/#{blob.key}"
  end
end
