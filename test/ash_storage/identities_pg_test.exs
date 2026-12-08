defmodule AshStorage.IdentitiesPgTest do
  # The identities of blob and attachment resources on Postgres, where unique
  # indexes enforce them, for a `belongs_to_resource` and a polymorphic
  # attachment resource
  use AshStorage.RepoCase, async: false

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Pipeline.{Rows, Scope}
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.{KnownGap, PgAttachment, PgBlob, PgPolymorphicPost, PgPost}
  alias Ecto.Adapters.SQL.Sandbox

  @gaps %{race_leaves_files: "#72"}

  defp post!(resource), do: Ash.create!(resource, %{title: "unique"})

  # A service that, while it uploads, has another blob row take the key: what
  # happens when another attach under the same fixed key commits between this
  # attach's lookup and its insert
  defmodule RacingService do
    @moduledoc false
    use AshStorage.Test.DelegatingService

    @impl true
    def upload(key, data, ctx) do
      Ash.Seed.seed!(AshStorage.IdentitiesPgTest.Racing.Blob, %{
        key: key,
        filename: "winner.txt",
        service_name: __MODULE__
      })

      AshStorage.Service.Test.upload(key, data, ctx)
    end
  end

  defmodule Racing do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.IdentitiesPgTest.RacingPost
  end

  defmodule RacingPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage]

    postgres do
      table "posts"
      repo(AshStorage.TestRepo)
    end

    storage do
      service({AshStorage.IdentitiesPgTest.RacingService, []})
      blob_resource(AshStorage.IdentitiesPgTest.Racing.Blob)
      attachment_resource(AshStorage.IdentitiesPgTest.Racing.Attachment)

      has_one_attached :cover_image do
        path(fn _ctx, _changeset -> "fixed/raced" end)
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]
    end
  end

  # Blob resources that declare an identity on `key` alone, as in
  # `AshStorage.IdentitiesTest`, over the test tables. Each test puts the
  # index in place inside the sandbox transaction.
  for {name, identity} <- [KeyOnly: :unique_key, KeyAlso: :unique_bare_key] do
    defmodule Module.concat([__MODULE__, name, Blob]) do
      @moduledoc false
      use Ash.Resource,
        domain: AshStorage.Test.OpenDomain,
        data_layer: AshPostgres.DataLayer,
        extensions: [AshStorage.BlobResource]

      postgres do
        table "storage_blobs"
        repo(AshStorage.TestRepo)
      end

      blob do
      end

      identities do
        identity identity, [:key]
      end

      attributes do
        uuid_primary_key :id
      end
    end

    defmodule Module.concat([__MODULE__, name, Attachment]) do
      @moduledoc false
      use Ash.Resource,
        domain: AshStorage.Test.OpenDomain,
        data_layer: AshPostgres.DataLayer,
        extensions: [AshStorage.AttachmentResource]

      postgres do
        table "storage_attachments"
        repo(AshStorage.TestRepo)
      end

      attachment do
        blob_resource(Module.concat([AshStorage.IdentitiesPgTest, name, Blob]))
        belongs_to_resource(:post, Module.concat([AshStorage.IdentitiesPgTest, name, Post]))
      end

      attributes do
        uuid_primary_key :id
      end
    end

    defmodule Module.concat([__MODULE__, name, Post]) do
      @moduledoc false
      use Ash.Resource,
        domain: AshStorage.Test.OpenDomain,
        data_layer: AshPostgres.DataLayer,
        extensions: [AshStorage]

      postgres do
        table "posts"
        repo(AshStorage.TestRepo)
      end

      storage do
        service({AshStorage.Test.NoHeadService, []})
        blob_resource(Module.concat([AshStorage.IdentitiesPgTest, name, Blob]))
        attachment_resource(Module.concat([AshStorage.IdentitiesPgTest, name, Attachment]))

        has_one_attached :fixed do
          path(fn _ctx, _changeset -> "fixed/pg" end)
        end
      end

      attributes do
        uuid_primary_key :id
        attribute :title, :string, allow_nil?: false, public?: true
      end

      actions do
        defaults [:read, :destroy, create: [:title]]
      end
    end
  end

  # Inside the action's transaction the index's refusal rolls the
  # transaction back, so the attach fails with the identity's error, not with
  # `:taken`, and its upload has already replaced the file (#72)
  test "a key taken between the lookup and the insert fails the attach with the identity's error" do
    post = Ash.create!(RacingPost, %{title: "loser"})

    assert {:error, %Ash.Error.Invalid{errors: errors}} =
             Operations.attach(post, :cover_image, "loser's bytes", filename: "l.txt")

    assert [%Ash.Error.Changes.InvalidAttribute{field: :key} = error] = errors
    assert error.message == "is already used by another file on this service"
    assert {:ok, "loser's bytes"} = Store.download("fixed/raced", [])
  end

  for host <- [PgPost, PgPolymorphicPost] do
    @host host

    describe "#{inspect(host)}" do
      test "a has_one_attached takes one attachment row per record and name" do
        post = post!(@host)
        {:ok, %{attachment: first, blob: blob}} = attach(post, :cover_image, "one")
        assert first.single == true

        params =
          first
          |> Map.take([:name, :single, :record_type, :record_id, :post_id])
          |> Map.reject(fn {_, value} -> is_nil(value) end)
          |> Map.put(:blob_id, blob.id)

        assert {:error, error} = Rows.create_attachment(first.__struct__, params, [])
        assert Exception.message(error) =~ "already has a file attached under this name"
      end

      test "a has_many takes several rows" do
        post = post!(@host)
        {:ok, %{attachment: one}} = attach(post, :documents, "one")
        {:ok, %{attachment: two}} = attach(post, :documents, "two")

        assert one.single == nil
        assert two.single == nil
        assert length(Ash.load!(post, :documents).documents) == 2
      end
    end
  end

  # Inside an action's transaction the attach fails with the identity's
  # error instead, as for a key taken between the lookup and the insert
  for {name, index} <- [
        {KeyOnly,
         "DROP INDEX storage_blobs_unique_key_index; " <>
           "CREATE UNIQUE INDEX storage_blobs_unique_key_index ON storage_blobs (key)"},
        {KeyAlso,
         "CREATE UNIQUE INDEX storage_blobs_unique_bare_key_index ON storage_blobs (key)"}
      ] do
    @blob Module.concat([__MODULE__, name, Blob])
    @post Module.concat([__MODULE__, name, Post])
    @index index

    test "a key another service uses is taken for prepare_direct_upload/3 (#{inspect(name)})" do
      for statement <- String.split(@index, "; "), do: TestRepo.query!(statement)

      Ash.Seed.seed!(@blob, %{key: "fixed/pg", filename: "f", service_name: Store})

      assert {:error, {:invalid_storage_key, :taken, "fixed/pg"}} =
               Operations.prepare_direct_upload(@post, :fixed, filename: "f")
    end
  end

  test "a blob's key names one file on a service" do
    attrs = %{key: "pg/taken", filename: "f", service_name: AshStorage.Service.Test}

    assert {:ok, _} = Rows.create_blob(PgBlob, attrs, :stored, [])

    assert {:error, {:invalid_storage_key, :taken, "pg/taken"}} =
             Rows.create_blob(PgBlob, attrs, :stored, [])
  end

  test "a variant generated twice is one row and one file" do
    {:ok, %{blob: source}} = attach(post!(PgPost), :cover_image, "x")
    {:ok, target} = AshStorage.Pipeline.resolve(PgPost, :cover_image)
    variant_def = Enum.find(target.attachment.variants, &(&1.name == :oban_upper))

    assert {:ok, one} =
             AshStorage.VariantGenerator.generate(source, variant_def, target, %Scope{})

    keys = Store.list_keys()

    assert {:ok, two} =
             AshStorage.VariantGenerator.generate(source, variant_def, target, %Scope{})

    assert two.id == one.id
    assert Store.list_keys() == keys
  end

  # A variant whose transform waits as long as the calling process says, so
  # that two calls overlap: both look for the variant before either inserts
  defmodule SlowVariant do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def transform(source, dest, _opts) do
      Process.sleep(Process.get(:variant_sleep, 0))
      File.cp!(source, dest)
      {:ok, %{}}
    end
  end

  test "of two calls that generate a variant at once, the second keeps the first's row" do
    {:ok, %{blob: source}} = attach(post!(PgPost), :cover_image, "x")
    {:ok, target} = AshStorage.Pipeline.resolve(PgPost, :cover_image)

    variant_def = %AshStorage.VariantDefinition{
      name: :slow,
      module: SlowVariant,
      generate: :on_demand
    }

    keys = Store.list_keys()

    [first, second] =
      [50, 400]
      |> Enum.map(fn sleep ->
        Task.async(fn ->
          Process.put(:variant_sleep, sleep)
          AshStorage.VariantGenerator.generate(source, variant_def, target, %Scope{})
        end)
      end)
      |> Task.await_many(10_000)

    assert {:ok, %{id: id} = winner} = first
    assert {:ok, %{id: ^id}} = second
    # the second call's upload is deleted again
    assert Store.list_keys() -- keys == [winner.key]
  end

  test "a variant inserted twice is refused by the index" do
    {:ok, %{blob: source}} = attach(post!(PgPost), :cover_image, "x")

    attrs = %{
      filename: "v",
      service_name: AshStorage.Service.Test,
      variant_of_blob_id: source.id,
      variant_name: "by_hand",
      variant_digest: "d"
    }

    assert {:ok, _} = Rows.create_variant(PgBlob, Map.put(attrs, :key, "pg/v1"), [])
    assert {:error, _} = Rows.create_variant(PgBlob, Map.put(attrs, :key, "pg/v2"), [])
  end

  # #82: concurrent attaches to one has_one. The race needs real commits, so
  # each attach runs on a connection of its own, outside the sandbox, and the
  # rows are deleted afterwards.
  # What always holds, whatever the timing: one row is left, at least one
  # attach succeeds, and each of the others fails with one of the two errors
  # a lost race gives. Starts together, and 5 and 20 ms apart.
  for stagger <- [0, 5, 20] do
    test "eight concurrent attaches to one has_one leave one row (starts #{stagger} ms apart)" do
      post = Sandbox.unboxed_run(TestRepo, fn -> post!(PgPost) end)
      stagger = unquote(stagger)

      try do
        results =
          1..8
          |> Enum.map(fn i ->
            Task.async(fn ->
              Process.sleep(i * stagger)

              Sandbox.unboxed_run(TestRepo, fn ->
                Operations.attach(post, :cover_image, "data#{i}", filename: "f#{i}.bin")
              end)
            end)
          end)
          |> Task.await_many(30_000)

        Process.put(:race_blobs, for({:ok, %{blob: blob}} <- results, do: blob.id))
        {oks, errors} = Enum.split_with(results, &match?({:ok, _}, &1))

        rows =
          Sandbox.unboxed_run(TestRepo, fn ->
            PgAttachment
            |> Ash.Query.filter(post_id == ^post.id and name == "cover_image")
            |> Ash.read!(action: :read_attachments)
          end)

        assert [row] = rows
        assert oks != []

        for {:error, error} <- errors do
          assert Exception.message(error) =~
                   ~r/already has a file attached under this name|Attempted to update stale record/
        end

        # the files of the attaches that failed stay in the service
        if errors != [] do
          KnownGap.check(@gaps, :race_leaves_files, fn ->
            blob = Sandbox.unboxed_run(TestRepo, fn -> Ash.get!(PgBlob, row.blob_id) end)
            assert Store.list_keys() == [blob.key]
          end)
        end
      after
        cleanup(post, Process.get(:race_blobs, []))
      end
    end
  end

  defp attach(record, name, content) do
    Operations.attach(record, name, content, filename: "#{name}.txt", content_type: "text/plain")
  end

  # Deletes what the race committed: the post, its attachment rows, every
  # blob a successful attach created (a replaced one is gone already) and the
  # variant job each of them enqueued, and the files
  defp cleanup(post, blob_ids) do
    Sandbox.unboxed_run(TestRepo, fn ->
      {:ok, id} = Ecto.UUID.dump(post.id)

      %{rows: rows} =
        TestRepo.query!("SELECT blob_id FROM storage_attachments WHERE post_id = $1", [id])

      TestRepo.query!("DELETE FROM storage_attachments WHERE post_id = $1", [id])

      ids = Enum.uniq(Enum.map(rows, fn [blob_id] -> Ecto.UUID.cast!(blob_id) end) ++ blob_ids)

      for blob_id <- ids do
        TestRepo.query!("DELETE FROM storage_blobs WHERE id = $1", [Ecto.UUID.dump!(blob_id)])

        TestRepo.query!("DELETE FROM oban_jobs WHERE args -> 'primary_key' ->> 'id' = $1", [
          blob_id
        ])
      end

      TestRepo.query!("DELETE FROM posts WHERE id = $1", [id])
    end)

    Store.reset!()
  end
end
