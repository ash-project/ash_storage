defmodule AshStorage.SweepTest do
  # `Operations.sweep/2` and the `:sweep_blob` action on ETS, where the sweep
  # reads its candidates by state and age and looks each up in the attachment
  # resources
  use AshStorage.StorageCase, async: false

  import ExUnit.CaptureLog

  import AshStorage.Test.Helpers,
    only: [direct_upload!: 4, prepared_blob!: 2, signed_id: 3, source: 1]

  alias AshStorage.Operations
  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: Store

  defmodule Main do
    @moduledoc false
    use AshStorage.Test.StorageResources, host: AshStorage.SweepTest.Post
  end

  # A second attachment resource of the same blob resource
  defmodule Other do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.SweepTest.Main.Blob,
      host: AshStorage.SweepTest.OtherPost
  end

  for {post, storage} <- [Post: Main, OtherPost: Other] do
    defmodule Module.concat(__MODULE__, post) do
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
        blob_resource(AshStorage.SweepTest.Main.Blob)
        attachment_resource(Module.concat(storage, Attachment))

        has_one_attached :cover do
          variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
        end
      end

      attributes do
        uuid_primary_key :id
      end

      actions do
        defaults [:read, :destroy, create: []]

        update :set_cover_blob do
          require_atomic? false
          argument :cover_blob_id, :string, allow_nil?: true

          change attach_blob(:cover, argument: :cover_blob_id)
        end
      end
    end
  end

  # A blob resource without multitenancy under an attachment resource with it
  defmodule Global do
    @moduledoc false
    use AshStorage.Test.StorageResources, host: AshStorage.SweepTest.Post, attachment: false
  end

  defmodule Scoped do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.SweepTest.Global.Blob,
      host: AshStorage.SweepTest.Post,
      multitenancy: :attribute
  end

  alias __MODULE__.{Main, OtherPost, Post}

  @blob Main.Blob

  defp post!(resource \\ Post), do: Ash.create!(resource, %{})

  defp attach!(post, content \\ "x") do
    {:ok, %{blob: blob}} =
      Operations.attach(post, :cover, content, filename: "x.txt", content_type: "text/plain")

    blob
  end

  # A blob with its file and no attachment row
  defp seeded!(attrs \\ %{}) do
    key = AshStorage.generate_key()
    {:ok, _} = Store.upload(key, source("x"), Context.new([]))

    Ash.Seed.seed!(
      @blob,
      Map.merge(%{key: key, filename: "x.txt", service_name: "test", state: :stored}, attrs)
    )
  end

  defp reread(blob, opts \\ []),
    do: Ash.get(blob.__struct__, blob.id, [action: :read_blobs, authorize?: false] ++ opts)

  defp variants(blob), do: Ash.load!(blob, :variants, authorize?: false).variants

  # Past the grace period of 48 hours
  defp aged!(blob, opts \\ []) do
    {:ok, blob} = reread(blob, opts)
    past = DateTime.add(DateTime.utc_now(), -3, :day)
    Ash.Seed.update!(blob, %{inserted_at: past, updated_at: past})
  end

  defp gone?(blob), do: match?({:error, _}, reread(blob)) and not Store.exists?(blob.key)

  describe "a blob past its grace period that no attachment row references is swept" do
    test "after a detach, with its variants" do
      post = post!()
      blob = attach!(post)
      [variant] = variants(blob)
      {:ok, _} = Operations.detach(post, :cover)
      aged!(blob)
      aged!(variant)

      assert {:ok, %{unattached: 1, marked: 1, purged: 1, errors: []}} = Operations.sweep(@blob)
      assert gone?(blob)
      assert gone?(variant)
    end

    test "when it was prepared for a direct upload and never attached" do
      {:ok, upload} =
        Operations.prepare_direct_upload(Post, :cover, filename: "d.txt", byte_size: 5)

      blob = prepared_blob!(upload, @blob)
      aged!(blob)

      assert {:ok, %{unattached: 1, purged: 1}} = Operations.sweep(@blob)
      assert {:error, _} = reread(blob)
    end

    test "when an attach of its direct upload failed, with its variants" do
      blob = direct_upload!(Post, :cover, "x", [])

      assert {:error, _} =
               post!()
               |> Ash.Changeset.for_update(:set_cover_blob, %{
                 cover_blob_id: signed_id(blob, Post, :cover)
               })
               |> Ash.Changeset.before_action(&Ash.Changeset.add_error(&1, "a later hook failed"))
               |> Ash.update()

      [variant] = variants(blob)
      aged!(blob)

      assert {:ok, %{unattached: 1, purged: 1}} = Operations.sweep(@blob)
      assert gone?(blob)
      assert gone?(variant)
    end
  end

  test "keeps a blob that is attached, attached through another attachment resource, or young, and a variant" do
    attached = aged!(attach!(post!()))
    [variant] = variants(attached)
    aged!(variant)
    elsewhere = aged!(attach!(post!(OtherPost)))
    young = seeded!()

    assert {:ok, %{unattached: 0, marked: 0}} = Operations.sweep(@blob)

    for blob <- [attached, variant, elsewhere, young] do
      assert {:ok, %{state: :stored}} = reread(blob)
    end
  end

  test "a blob inserted long ago and detached now is kept for the grace period" do
    post = post!()
    blob = aged!(attach!(post))
    {:ok, _} = Operations.detach(post, :cover)

    assert {:ok, %{unattached: 0}} = Operations.sweep(@blob)
    assert {:ok, %{state: :stored}} = reread(blob)

    aged!(blob)
    assert {:ok, %{purged: 1}} = Operations.sweep(@blob)
  end

  test ":sweep_blob leaves an attached and a young blob as they are, and succeeds" do
    for blob <- [aged!(attach!(post!())), seeded!()] do
      {:ok, before} = reread(blob)

      assert {:ok, _} = Ash.update(before, %{}, action: :sweep_blob, authorize?: false)
      assert {:ok, after_sweep} = reread(blob)
      assert after_sweep.state == :stored
      assert after_sweep.updated_at == before.updated_at
    end
  end

  test "takes at most :limit blobs, oldest first" do
    [oldest, older, newest] =
      for days <- [5, 4, 3] do
        past = DateTime.add(DateTime.utc_now(), -days, :day)
        Ash.Seed.update!(seeded!(), %{updated_at: past})
      end

    assert {:ok, %{unattached: 2, marked: 2, purged: 2}} = Operations.sweep(@blob, limit: 2)
    assert {:error, _} = reread(oldest)
    assert {:error, _} = reread(older)
    assert {:ok, _} = reread(newest)
  end

  test "a dry run counts and changes nothing" do
    unattached = aged!(seeded!())
    purging = seeded!(%{state: :purging})

    assert {:ok, counts} = Operations.sweep(@blob, dry_run?: true)

    assert counts == %{
             purging: 1,
             unattached: 1,
             marked: 0,
             purged: 0,
             restored: 0,
             errors: []
           }

    assert {:ok, %{state: :stored}} = reread(unattached)
    assert {:ok, %{state: :purging}} = reread(purging)
  end

  test "purges what is marked first, and counts a marked blob an attachment row references as restored" do
    marked = seeded!(%{state: :purging})
    post = post!()
    referenced = seeded!(%{state: :purging})

    Ash.Seed.seed!(Main.Attachment, %{
      name: "cover",
      single: true,
      post_id: post.id,
      blob_id: referenced.id
    })

    capture_log(fn ->
      assert {:ok, %{purging: 2, purged: 1, restored: 1, errors: []}} = Operations.sweep(@blob)
    end)

    assert {:error, _} = reread(marked)
    assert {:ok, %{state: :stored}} = reread(referenced)
  end

  test "a file that cannot be deleted is an error, and its blob stays marked" do
    blob = aged!(seeded!(%{service_name: "failing_delete"}))

    log =
      capture_log(fn ->
        assert {:ok, %{marked: 1, purged: 0, errors: [{id, _}]}} = Operations.sweep(@blob)
        assert id == blob.id
      end)

    assert log =~ "could not purge"
    assert {:ok, %{state: :purging}} = reread(blob)
  end

  describe "sweeps the tenant in its options" do
    for {config, tenant} <- [
          context: quote(do: Ash.UUID.generate()),
          attribute: quote(do: %AshStorage.Test.Tenant{id: Ash.UUID.generate()})
        ] do
      test "under #{config} multitenancy" do
        m = AshStorage.Test.MatrixConfig.build(unquote(config))
        [one, two] = [unquote(tenant), unquote(tenant)]

        [kept, swept, other] =
          for {tenant, detach?} <- [{one, false}, {one, true}, {two, true}] do
            post = Ash.create!(m.post, %{slug: Ash.UUID.generate()}, tenant: tenant)

            {:ok, %{blob: blob}} =
              Operations.attach(post, :plain, "x", filename: "x.txt", tenant: tenant)

            if detach?, do: {:ok, _} = Operations.detach(post, :plain, tenant: tenant)
            aged!(blob, tenant: tenant)
          end

        assert {:ok, %{unattached: 1, purged: 1}} = Operations.sweep(m.blob, tenant: one)
        assert {:error, _} = reread(swept, tenant: one)
        assert {:ok, _} = reread(kept, tenant: one)
        assert {:ok, _} = reread(other, tenant: two)
      end
    end
  end

  test "refuses a blob resource whose multitenancy differs from an attachment resource's" do
    assert {:error, %AshStorage.Error.Invalid{reason: {:tenancy_mismatch, detail}} = error} =
             Operations.sweep(__MODULE__.Global.Blob)

    assert error.operation == :sweep
    assert detail =~ "the attachment resource #{inspect(__MODULE__.Scoped.Attachment)}"
  end
end
