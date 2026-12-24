defmodule AshStorage.PruneVariantsTest do
  # `Operations.prune_variants/2` on ETS
  use AshStorage.StorageCase, async: false

  import ExUnit.CaptureLog

  import AshStorage.Test.Helpers, only: [source: 1]

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: Store

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources, hosts: [{"post", AshStorage.PruneVariantsTest.Post}]
  end

  defmodule Post do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:test)
      attachment_resource(AshStorage.PruneVariantsTest.Storage.Attachment)

      has_one_attached :cover do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  # A resource that is no storage host, listed as a host
  defmodule Plain do
    @moduledoc false
    use Ash.Resource, domain: AshStorage.Test.OpenDomain, data_layer: Ash.DataLayer.Ets

    attributes do
      uuid_primary_key :id
    end
  end

  # A host that cannot be loaded, listed as a host
  defmodule Unloadable do
    @moduledoc false
    use AshStorage.Test.StorageResources, hosts: [{"ghost", AshStorage.PruneVariantsTest.Ghost}]
  end

  defmodule Mislisted do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      hosts: [{"plain", AshStorage.PruneVariantsTest.Plain}]
  end

  @blob Storage.Blob

  defp attach! do
    post = Ash.create!(Post, %{})

    {:ok, %{blob: source}} =
      Operations.attach(post, :cover, "hello", filename: "x.txt", content_type: "text/plain")

    source
  end

  defp variants(source) do
    @blob
    |> Ash.Query.filter(variant_of_blob_id == ^source.id)
    |> Ash.read!(action: :read_blobs, authorize?: false)
  end

  defp current(source), do: Enum.find(variants(source), &(&1.variant_name == "upper"))

  # A variant row of `source`, with its file, that the declaration does not
  # produce unless `attrs` says so
  defp variant!(source, attrs \\ %{}) do
    key = AshStorage.generate_key()
    {:ok, _} = Store.upload(key, source("v"), Context.new([]))

    Ash.Seed.seed!(
      @blob,
      Map.merge(
        %{
          key: key,
          filename: "v.txt",
          service_name: "test",
          state: :stored,
          variant_of_blob_id: source.id,
          variant_name: "upper",
          variant_digest: "v1:older",
          variant_status: :ready
        },
        attrs
      )
    )
  end

  defp gone?(row) do
    match?({:error, _}, Ash.get(@blob, row.id, action: :read_blobs, authorize?: false)) and
      not Store.exists?(row.key)
  end

  defp attachment_row(source) do
    Storage.Attachment
    |> Ash.Query.filter(blob_id == ^source.id)
    |> Ash.read_one!(action: :read_attachments, authorize?: false)
  end

  describe "a variant no declaration produces is removed, with its file" do
    test "of an older definition; the current one stays" do
      source = attach!()
      ready = current(source)
      older = variant!(source)

      assert Operations.prune_variants(@blob) ==
               {:ok, %{stale: 1, purged: 1, restored: 0, errors: []}}

      assert gone?(older)
      assert current(source).id == ready.id
      assert Store.exists?(ready.key)
    end

    test "no longer declared" do
      source = attach!()
      dropped = variant!(source, %{variant_name: "dropped"})

      assert {:ok, %{stale: 1, purged: 1}} = Operations.prune_variants(@blob)
      assert gone?(dropped)
    end

    test "of an attachment no longer declared" do
      source = attach!()
      ready = current(source)
      Ash.Seed.update!(attachment_row(source), %{name: "old_cover"})

      assert {:ok, %{stale: 1, purged: 1}} = Operations.prune_variants(@blob)
      assert gone?(ready)
    end

    test "of a host no longer declared" do
      source = attach!()
      ready = current(source)
      Ash.Seed.update!(attachment_row(source), %{record_type: "old_post"})

      assert {:ok, %{stale: 1, purged: 1}} = Operations.prune_variants(@blob)
      assert gone?(ready)
    end

    test "of every status but one being generated" do
      source = attach!()
      past = DateTime.add(DateTime.utc_now(), -1, :day)

      rows =
        for {status, i} <- Enum.with_index([:pending, :failed, :not_applicable]) do
          variant!(source, %{variant_status: status, variant_digest: "v1:old#{i}"})
        end

      expired =
        variant!(source, %{
          variant_status: :processing,
          variant_digest: "v1:expired",
          updated_at: past
        })

      assert {:ok, %{stale: 4, purged: 4}} = Operations.prune_variants(@blob)
      assert Enum.all?([expired | rows], &gone?/1)
    end
  end

  test "a variant being generated, whose variant_timeout has not passed, stays" do
    source = attach!()
    live = variant!(source, %{variant_status: :processing})

    assert Operations.prune_variants(@blob) ==
             {:ok, %{stale: 0, purged: 0, restored: 0, errors: []}}

    refute gone?(live)
  end

  test "the variants of a source that no attachment row references are left to the sweep" do
    source = attach!()
    older = variant!(source)
    Ash.destroy!(attachment_row(source), action: :destroy_attachment, authorize?: false)

    assert Operations.prune_variants(@blob) ==
             {:ok, %{stale: 0, purged: 0, restored: 0, errors: []}}

    refute gone?(older)
  end

  test "dry_run? counts and changes nothing" do
    source = attach!()
    older = variant!(source)

    assert Operations.prune_variants(@blob, dry_run?: true) ==
             {:ok, %{stale: 1, purged: 0, restored: 0, errors: []}}

    assert {:ok, %{state: :stored, variant_status: :ready}} =
             Ash.get(@blob, older.id, action: :read_blobs, authorize?: false)
  end

  test ":limit bounds the stale variants taken, past any number of current ones" do
    for _ <- 1..150, do: attach!()
    source = attach!()

    # last by key, after 151 current variants
    last =
      variant!(source, %{
        id: "ffffffff-ffff-4fff-bfff-ffffffffffff",
        variant_digest: "v1:last"
      })

    first =
      variant!(source, %{
        id: "ffffffff-ffff-4fff-bfff-fffffffffffe",
        variant_digest: "v1:first"
      })

    assert {:ok, %{stale: 1, purged: 1}} = Operations.prune_variants(@blob, limit: 1)
    assert gone?(first)
    refute gone?(last)

    assert {:ok, %{stale: 1, purged: 1}} = Operations.prune_variants(@blob, limit: 1)
    assert gone?(last)
  end

  test "a variant whose file cannot be deleted stays marked, for the next call" do
    source = attach!()
    older = variant!(source, %{service_name: "failing_delete"})

    log =
      capture_log(fn ->
        assert {:ok, %{stale: 1, purged: 0, errors: [{id, _}]}} = Operations.prune_variants(@blob)
        assert id == older.id
      end)

    assert log =~ "could not purge"

    assert {:ok, %{state: :purging}} =
             Ash.get(@blob, older.id, action: :read_blobs, authorize?: false)
  end

  test "a host the attachment resource lists that is no storage host fails the call, naming it" do
    assert {:error, %AshStorage.Error.Invalid{reason: {:not_a_storage_host, detail}}} =
             Operations.prune_variants(Mislisted.Blob)

    assert detail =~ inspect(Plain)
  end

  test "a host the attachment resource lists that cannot be loaded fails the call, naming it" do
    assert {:error, %AshStorage.Error.Invalid{reason: {:host_not_loaded, detail}} = error} =
             Operations.prune_variants(Unloadable.Blob)

    assert detail =~ "the host AshStorage.PruneVariantsTest.Ghost"
    assert Exception.message(error) =~ "cannot be loaded"
  end

  test "a stale variant that an attachment row references is not counted, and does not use up :limit" do
    source = attach!()

    held =
      variant!(source, %{
        id: "ffffffff-ffff-4fff-bfff-fffffffffffd",
        variant_digest: "v1:held"
      })

    Ash.Seed.seed!(Storage.Attachment, %{
      blob_id: held.id,
      name: "cover",
      record_type: "post",
      record_id: Ash.UUID.generate()
    })

    older =
      variant!(source, %{
        id: "ffffffff-ffff-4fff-bfff-fffffffffffe",
        variant_digest: "v1:older"
      })

    assert Operations.prune_variants(@blob, limit: 1, dry_run?: true) ==
             {:ok, %{stale: 1, purged: 0, restored: 0, errors: []}}

    assert Operations.prune_variants(@blob, limit: 1) ==
             {:ok, %{stale: 1, purged: 1, restored: 0, errors: []}}

    assert gone?(older)
    refute gone?(held)
  end
end
