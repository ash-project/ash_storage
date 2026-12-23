defmodule AshStorage.PurgeMarkedTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [source: 1]

  import ExUnit.CaptureLog

  alias AshStorage.Operations
  alias AshStorage.Pipeline.{Purge, Scope}
  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.Blob
  alias AshStorage.Test.Matrix.Plain.Post

  defmodule Tenanted do
    @moduledoc false
    use AshStorage.Test.StorageResources, multitenancy: :attribute, attachment: false
  end

  # A post with `content` attached as `:doc`, which has an eager variant
  defp attached!(content) do
    post = Ash.create!(Post, %{slug: content})

    {:ok, %{blob: blob}} =
      Operations.attach(post, :doc, content,
        filename: "#{content}.txt",
        content_type: "text/plain"
      )

    [variant] = Ash.load!(blob, :variants).variants
    %{post: post, blob: blob, variant: variant}
  end

  # A blob with its file and no attachment row, in `state`
  defp seeded!(resource \\ Blob, state, attrs \\ %{}) do
    key = AshStorage.generate_key()
    {:ok, _} = Store.upload(key, source("x"), Context.new([]))

    Ash.Seed.seed!(
      resource,
      Map.merge(
        %{key: key, filename: "x.txt", service_name: "test", state: state},
        attrs
      )
    )
  end

  defp mark!(blob), do: Ash.Seed.update!(blob, %{state: :purging})

  defp fail_deletes!(blob),
    do: Ash.Seed.update!(blob, %{service_name: "failing_delete"})

  defp reload(blob), do: Ash.get!(blob.__struct__, blob.id, action: :read_blobs)

  describe ":purge_blob" do
    test "refuses a blob an attachment row references" do
      %{blob: blob} = attached!("used")

      assert {:error, %Ash.Error.Invalid{errors: [%AshStorage.Error.PurgeRefused{} = refused]}} =
               Ash.destroy(blob, action: :purge_blob)

      assert refused.reason == :in_use
      assert Exception.message(refused) =~ "an attachment row still references it"

      assert {:ok, _} = Ash.get(Blob, blob.id)
      assert Store.exists?(blob.key)
    end

    test "puts a blob marked for purge that an attachment row references back to :stored" do
      %{post: post, blob: blob, variant: variant} = attached!("marked")
      blob = mark!(blob)

      log =
        capture_log(fn ->
          assert {:error, _} = Ash.destroy(blob, action: :purge_blob)
        end)

      assert reload(blob).state == :stored
      assert Ash.load!(post, :doc).doc.blob_id == blob.id
      assert {:ok, _} = Ash.get(Blob, variant.id)
      assert Store.exists?(blob.key)
      assert Store.exists?(variant.key)
      assert length(String.split(log, "AshStorage restored the blob")) == 2
    end

    test "writes nothing to a stored blob it refuses" do
      %{blob: blob} = attached!("stored")
      blob = reload(blob)

      assert {:error, _} = Ash.destroy(blob, action: :purge_blob)

      assert reload(blob).updated_at == blob.updated_at
    end
  end

  describe "purge_marked/2" do
    test "purges the marked blobs with their variants and files, and no others" do
      %{post: post, blob: blob, variant: variant} = attached!("marked")
      assert {:ok, [_]} = Operations.detach(post, :doc)
      blob = mark!(blob)
      %{blob: kept} = attached!("kept")
      stored = seeded!(:stored)
      pending = seeded!(:pending)

      assert {:ok, %{purged: 1, restored: 0, errors: []}} = Operations.purge_marked(Blob)

      for gone <- [blob, variant] do
        assert {:error, _} = Ash.get(Blob, gone.id)
        refute Store.exists?(gone.key)
      end

      for left <- [kept, stored, pending] do
        assert {:ok, _} = Ash.get(Blob, left.id)
        assert Store.exists?(left.key)
      end
    end

    test "purges at most :limit blobs, in the order of their keys" do
      [first, second, third] = Enum.sort_by(for(_ <- 1..3, do: seeded!(:purging)), & &1.id)

      assert {:ok, %{purged: 2}} = Operations.purge_marked(Blob, limit: 2)

      assert {:error, _} = Ash.get(Blob, first.id)
      assert {:error, _} = Ash.get(Blob, second.id)
      assert reload(third).state == :purging
    end

    # Without transactions the file goes before its row, so the row stays
    test "keeps a blob whose file can't be deleted, and purges it once the file can be" do
      blob = :purging |> seeded!() |> fail_deletes!()

      log =
        capture_log(fn ->
          assert {:ok, %{purged: 0, restored: 0, errors: [{id, reason}]}} =
                   Operations.purge_marked(Blob)

          assert id == blob.id

          assert %Ash.Error.Invalid{errors: [%AshStorage.Error.PurgeRefused{} = refused]} =
                   reason

          assert refused.reason == :file_not_deleted
          assert refused.blob_id == blob.id
        end)

      assert log =~
               ~s(could not delete the file "#{blob.key}" from AshStorage.Test.FailingDeleteService)

      assert reload(blob).state == :purging
      assert Store.exists?(blob.key)

      Ash.Seed.update!(blob, %{service_name: "test"})

      assert {:ok, %{purged: 1, errors: []}} = Operations.purge_marked(Blob)
      assert {:error, _} = Ash.get(Blob, blob.id)
      refute Store.exists?(blob.key)
    end

    test "purges only the tenant's blobs" do
      [ours, theirs] = [Ash.UUID.generate(), Ash.UUID.generate()]
      mine = seeded!(Tenanted.Blob, :purging, %{org_id: ours})
      other = seeded!(Tenanted.Blob, :purging, %{org_id: theirs})

      assert {:ok, %{purged: 1}} = Operations.purge_marked(Tenanted.Blob, tenant: ours)

      assert {:error, _} = Ash.get(Tenanted.Blob, mine.id, tenant: ours)
      assert {:ok, _} = Ash.get(Tenanted.Blob, other.id, tenant: theirs)
      assert Store.exists?(other.key)
    end
  end

  describe "Purge.restore/2" do
    test "leaves a marked blob that nothing references, and a stored one, as they are" do
      marked = :purging |> seeded!() |> reload()
      %{blob: stored} = attached!("stored")
      stored = reload(stored)

      for blob <- [marked, stored] do
        assert Purge.restore(blob, Scope.from_opts([])) == :unchanged
        assert reload(blob).state == blob.state
        assert reload(blob).updated_at == blob.updated_at
      end
    end
  end
end
