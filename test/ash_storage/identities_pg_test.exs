defmodule AshStorage.IdentitiesPgTest do
  # The identities of blob and attachment resources on Postgres, where unique
  # indexes enforce them, for a `belongs_to_resource` and a polymorphic
  # attachment resource
  use AshStorage.RepoCase, async: false

  require Ash.Query

  import AshStorage.Test.Helpers, only: [drain: 2]

  alias AshStorage.Operations
  alias AshStorage.Pipeline.{Rows, Scope}
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.{PgAttachment, PgBlob, PgPolymorphicPost, PgPost}
  alias Ecto.Adapters.SQL.Sandbox

  defp post!(resource), do: Ash.create!(resource, %{title: "unique"})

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
        signing_secret "ash-storage-test-signing-secret-0123456789"
      end

      services do
        service :test, {AshStorage.Service.Test, []}
        service :elsewhere, {AshStorage.Service.Test, []}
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
        service(:elsewhere)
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

  # The lookup before the insert is on the new blob's service, so here the
  # index refuses the insert, before anything is uploaded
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

    test "a key another service uses is taken, with nothing uploaded (#{inspect(name)})" do
      for statement <- String.split(@index, "; "), do: TestRepo.query!(statement)

      Ash.Seed.seed!(@blob, %{key: "fixed/pg", filename: "f", service_name: "test"})

      assert {:error, error} =
               Operations.attach(post!(@post), :fixed, "bytes", filename: "f")

      assert Exception.message(error) =~ ~s({:invalid_storage_key, :taken, "fixed/pg"})
      assert Store.list_keys() == []

      assert {:error, {:invalid_storage_key, :taken, "fixed/pg"}} =
               Operations.prepare_direct_upload(@post, :fixed, filename: "f", byte_size: 5)
    end
  end

  test "a blob's key names one file on a service" do
    attrs = %{key: "pg/taken", filename: "f", service_name: "test"}

    assert {:ok, _} = Rows.create_blob(PgBlob, attrs, :stored, [])

    assert {:error, {:invalid_storage_key, :taken, "pg/taken"}} =
             Rows.create_blob(PgBlob, attrs, :stored, [])
  end

  test "a variant generated twice is one row and one file" do
    {:ok, %{blob: source}} = attach(post!(PgPost), :cover_image, "x")
    {:ok, target} = AshStorage.Pipeline.resolve(PgPost, :cover_image)
    variant_def = Enum.find(target.attachment.variants, &(&1.name == :oban_upper))

    assert {:ok, one} =
             AshStorage.VariantGenerator.generate(source, variant_def, target, %Scope{}, :request)

    keys = Store.list_keys()

    assert {:ok, two} =
             AshStorage.VariantGenerator.generate(source, variant_def, target, %Scope{}, :request)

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

  test "of two calls that generate a variant at once, the second finds it claimed and uploads nothing" do
    {:ok, %{blob: source}} = attach(post!(PgPost), :cover_image, "x")
    {:ok, target} = AshStorage.Pipeline.resolve(PgPost, :cover_image)

    variant_def = %AshStorage.VariantDefinition{
      name: :slow,
      module: SlowVariant,
      generate: :on_demand
    }

    keys = Store.list_keys()

    # the second starts while the first transforms
    [first, second] =
      [400, 0]
      |> Enum.map(fn sleep ->
        task =
          Task.async(fn ->
            Process.put(:variant_sleep, sleep)
            AshStorage.VariantGenerator.generate(source, variant_def, target, %Scope{}, :request)
          end)

        Process.sleep(100)
        task
      end)
      |> Task.await_many(10_000)

    assert {:ok, winner} = first
    assert {:error, :not_claimable} = second
    assert Store.list_keys() -- keys == [winner.key]
  end

  test "a variant inserted twice is refused by the index" do
    {:ok, %{blob: source}} = attach(post!(PgPost), :cover_image, "x")

    attrs = %{
      filename: "v",
      service_name: "test",
      variant_of_blob_id: source.id,
      variant_name: "by_hand",
      variant_digest: "d"
    }

    assert {:ok, _} = Rows.create_variant(PgBlob, Map.put(attrs, :key, "pg/v1"), [])
    assert {:error, _} = Rows.create_variant(PgBlob, Map.put(attrs, :key, "pg/v2"), [])
  end

  # Hosts whose record the attach cannot read again to lock it: one without
  # a primary read, one whose primary read needs an argument
  for host <- [NoReadPost, ArgReadPost] do
    defmodule Module.concat([__MODULE__, host, Storage]) do
      @moduledoc false
      use AshStorage.Test.StorageResources,
        data_layer: :postgres,
        host: Module.concat(AshStorage.IdentitiesPgTest, host)
    end
  end

  defmodule NoReadPost do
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
      service(:test)
      blob_resource(AshStorage.IdentitiesPgTest.NoReadPost.Storage.Blob)
      attachment_resource(AshStorage.IdentitiesPgTest.NoReadPost.Storage.Attachment)

      has_one_attached(:cover_image)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:destroy, create: [:title]]
    end
  end

  defmodule ArgReadPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage],
      primary_read_warning?: false

    postgres do
      table "posts"
      repo(AshStorage.TestRepo)
    end

    storage do
      service(:test)
      blob_resource(AshStorage.IdentitiesPgTest.ArgReadPost.Storage.Blob)
      attachment_resource(AshStorage.IdentitiesPgTest.ArgReadPost.Storage.Attachment)

      has_one_attached(:cover_image)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:destroy, create: [:title]]

      read :by_title do
        primary? true
        argument :title, :string, allow_nil?: false
        filter expr(title == ^arg(:title))
      end
    end
  end

  for host <- [NoReadPost, ArgReadPost] do
    test "an attach to a has_one of #{inspect(host)} replaces the file without the lock" do
      post = Ash.Seed.seed!(unquote(host), %{title: "t"})

      assert {:ok, _} = attach(post, :cover_image, "one")
      assert {:ok, _} = attach(post, :cover_image, "two")
    end
  end

  # #82: concurrent attaches to one has_one. The race needs real commits, so
  # each attach runs on a connection of its own, outside the sandbox, and the
  # rows are deleted afterwards.
  # Each attach locks the post's row, so they replace one another in turn:
  # all succeed, and once the purge jobs ran one row and its blob's files are
  # left. Starts together, and 5 and 20 ms apart; and together, each inside
  # a transaction of the caller's.
  for {stagger, nested?} <- [{0, false}, {5, false}, {20, false}, {0, true}] do
    test "eight concurrent attaches to one has_one all succeed and leave one row (starts #{stagger} ms apart#{if nested?, do: ", nested"})" do
      post = Sandbox.unboxed_run(TestRepo, fn -> post!(PgPost) end)
      stagger = unquote(stagger)
      nested? = unquote(nested?)

      try do
        results =
          1..8
          |> Enum.map(fn i ->
            Task.async(fn ->
              Process.sleep(i * stagger)

              Sandbox.unboxed_run(TestRepo, fn ->
                attach = fn ->
                  Operations.attach(post, :cover_image, "data#{i}", filename: "f#{i}.bin")
                end

                if nested?, do: unwrap(TestRepo.transaction(attach)), else: attach.()
              end)
            end)
          end)
          |> Task.await_many(30_000)

        Process.put(:race_blobs, for({:ok, %{blob: blob}} <- results, do: blob.id))

        assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)

        assert %{failure: 0} =
                 Sandbox.unboxed_run(TestRepo, fn -> drain(PgBlob, :purge_blob) end)

        {rows, blobs} =
          Sandbox.unboxed_run(TestRepo, fn ->
            rows =
              PgAttachment
              |> Ash.Query.filter(post_id == ^post.id and name == "cover_image")
              |> Ash.read!(action: :read_attachments)

            ids = Process.get(:race_blobs)

            blobs =
              PgBlob
              |> Ash.Query.filter(id in ^ids or variant_of_blob_id in ^ids)
              |> Ash.read!(action: :read_blobs)

            {rows, blobs}
          end)

        assert [%{blob_id: blob_id}] = rows
        assert [^blob_id] = for(%{variant_of_blob_id: nil, id: id} <- blobs, do: id)
        assert Enum.sort(Store.list_keys()) == Enum.sort(Enum.map(blobs, & &1.key))
      after
        cleanup(post, Process.get(:race_blobs, []))
      end
    end
  end

  defp unwrap({:ok, result}), do: result
  defp unwrap({:error, _} = error), do: error

  defp attach(record, name, content) do
    Operations.attach(record, name, content, filename: "#{name}.txt", content_type: "text/plain")
  end

  # Deletes what the race committed: the post, its attachment rows, every
  # blob a successful attach created (a replaced one is gone already) with
  # its variant rows, the jobs enqueued for them, and the files
  defp cleanup(post, blob_ids) do
    Sandbox.unboxed_run(TestRepo, fn ->
      {:ok, id} = Ecto.UUID.dump(post.id)

      %{rows: rows} =
        TestRepo.query!("SELECT blob_id FROM storage_attachments WHERE post_id = $1", [id])

      TestRepo.query!("DELETE FROM storage_attachments WHERE post_id = $1", [id])

      ids = Enum.uniq(Enum.map(rows, fn [blob_id] -> Ecto.UUID.cast!(blob_id) end) ++ blob_ids)

      for blob_id <- ids do
        AshStorage.Test.Helpers.delete_variant_rows!(TestRepo, blob_id)
        TestRepo.query!("DELETE FROM storage_blobs WHERE id = $1", [Ecto.UUID.dump!(blob_id)])

        TestRepo.query!("DELETE FROM oban_jobs WHERE args -> 'primary_key' ->> 'id' = $1", [
          blob_id
        ])
      end

      TestRepo.query!("DELETE FROM posts WHERE id = $1", [id])
      AshStorage.Test.Helpers.delete_jobs_of_missing_blobs!(TestRepo)
    end)

    Store.reset!()
  end
end
