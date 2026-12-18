defmodule AshStorage.PruneVariantsPgTest do
  # `Operations.prune_variants/2` on Postgres, where the blob resource has a
  # `:purge_blob` trigger, whose jobs then purge what the call marks
  use AshStorage.RepoCase, async: false

  import AshStorage.Test.Helpers, only: [drain: 2, source: 1, update_with_blob: 3]

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Pipeline.{Purge, Scope}
  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.{PgBlob, PgPost}

  defp read(id), do: Ash.get(PgBlob, id, action: :read_blobs, authorize?: false)

  test "marks a stale variant under its source's lock and leaves it to the trigger's jobs" do
    post = Ash.create!(PgPost, %{title: "prune"})

    {:ok, %{blob: source}} =
      Operations.attach(post, :cover_image, "hello",
        filename: "p.txt",
        content_type: "text/plain"
      )

    key = AshStorage.generate_key()
    {:ok, _} = Store.upload(key, source("v"), Context.new([]))

    older =
      Ash.Seed.seed!(PgBlob, %{
        key: key,
        filename: "v.txt",
        service_name: "test",
        state: :stored,
        variant_of_blob_id: source.id,
        variant_name: "eager_upper",
        variant_digest: "v1:older",
        variant_status: :ready
      })

    current =
      PgBlob
      |> Ash.Query.filter(variant_of_blob_id == ^source.id and id != ^older.id)
      |> Ash.read!(action: :read_blobs, authorize?: false)

    assert Operations.prune_variants(PgBlob, limit: 1) ==
             {:ok, %{stale: 1, purged: 0, restored: 0, errors: []}}

    assert {:ok, %{state: :purging}} = read(older.id)

    assert %{failure: 0} = drain(PgBlob, :purge_blob)
    assert {:error, _} = read(older.id)
    refute Store.exists?(key)

    for row <- current do
      assert {:ok, %{state: state}} = read(row.id)
      assert state != :purging
    end
  end

  defp variant_rows(source) do
    PgBlob
    |> Ash.Query.filter(variant_of_blob_id == ^source.id)
    |> Ash.read!(action: :read_blobs, authorize?: false)
    |> Map.new(&{&1.variant_name, &1})
  end

  # The blob is held by `:fragile` of another post throughout, so the prune
  # judges it; `:cover_image`, which declares `:eager_upper` and
  # `:oban_upper`, lets it go and takes it back
  test "an attach after the mark puts the variants back, and their purge leaves them" do
    post = Ash.create!(PgPost, %{title: "prune"})

    {:ok, %{blob: source}} =
      Operations.attach(post, :cover_image, "hello",
        filename: "p.txt",
        content_type: "text/plain"
      )

    assert %{failure: 0} = drain(PgBlob, :generate_variant)
    {:ok, _} = update_with_blob(Ash.create!(PgPost, %{title: "holder"}), :fragile, source)
    {:ok, _} = Operations.detach(post, :cover_image)

    assert {:ok, %{stale: 2, purged: 0}} = Operations.prune_variants(PgBlob)
    marked = variant_rows(source)
    assert marked["eager_upper"].state == :purging
    assert marked["oban_upper"].state == :purging

    assert {:ok, post} = update_with_blob(post, :cover_image, source)

    kept = variant_rows(source)
    assert kept["eager_upper"].state == :stored
    assert kept["oban_upper"].state == :stored

    # a purge that was given the row while it was marked leaves it
    assert {:error, error} =
             Ash.destroy(marked["eager_upper"], action: :purge_blob, authorize?: false)

    assert %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} = stale]} = error
    assert stale.filter == %{id: marked["eager_upper"].id, state: :purging}

    assert %{purged: 0, restored: 1, errors: []} =
             Purge.execute([marked["oban_upper"]], %Scope{})

    # the jobs the prune enqueued find nothing to do
    assert %{failure: 0} = drain(PgBlob, :purge_blob)

    for name <- ["eager_upper", "oban_upper"] do
      assert {:ok, %{state: :stored, key: key}} = read(kept[name].id)
      assert Store.exists?(key)
    end

    post = Ash.load!(post, :cover_image_eager_upper_url)
    assert is_binary(post.cover_image_eager_upper_url)
  end
end
