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
  alias AshStorage.Test.{Locks, PgAttachment, PgBlob, PgPolymorphicPost, PgPost}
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
      use AshStorage.Test.PgHost,
        storage:
          {Module.concat([AshStorage.IdentitiesPgTest, name, Blob]),
           Module.concat([AshStorage.IdentitiesPgTest, name, Attachment])},
        service: :elsewhere

      storage do
        has_one_attached :fixed do
          path(fn _ctx, _changeset -> "fixed/pg" end)
        end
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

      assert Exception.message(error) =~ ~s[:taken (for key "fixed/pg")]
      assert Store.list_keys() == []

      assert {:error, %AshStorage.Error.Invalid{reason: :taken, key: "fixed/pg"}} =
               Operations.prepare_direct_upload(@post, :fixed, filename: "f", byte_size: 5)
    end
  end

  test "a blob's key names one file on a service" do
    attrs = %{key: "pg/taken", filename: "f", service_name: "test"}

    assert {:ok, _} = Rows.create_blob(PgBlob, attrs, :stored, [])

    assert {:error, %AshStorage.Error.Invalid{reason: :taken, key: "pg/taken"}} =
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
    use AshStorage.Test.PgHost,
      storage: AshStorage.IdentitiesPgTest.NoReadPost.Storage,
      attachments: [:cover_image],
      defaults: [:destroy, create: [:title]]
  end

  defmodule ArgReadPost do
    @moduledoc false
    use AshStorage.Test.PgHost,
      storage: AshStorage.IdentitiesPgTest.ArgReadPost.Storage,
      attachments: [:cover_image],
      defaults: [:destroy, create: [:title]],
      resource: [primary_read_warning?: false]

    actions do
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

      assert {:ok, %{blob: old}} = attach(post, :cover_image, "one")

      {{:ok, %{blob: new}}, locks} =
        with_record_locks(fn -> attach(post, :cover_image, "two") end)

      assert locks == []

      assert [row] = attachment_rows(new, post)
      assert row.blob_id == new.id
      assert Store.list_keys() == [new.key]
      assert {:error, _} = Ash.get(old.__struct__, old.id, action: :read_blobs)
    end
  end

  test "an attach to a has_one of a host that can be read again locks its record" do
    post = post!(PgPost)
    assert {:ok, _} = attach(post, :cover_image, "one")

    assert {{:ok, _}, [_ | _]} =
             with_record_locks(fn -> attach(post, :cover_image, "two") end)
  end

  defp attachment_rows(blob, post) do
    [attachment] = AshStorage.BlobResource.Info.attachment_resources(blob.__struct__)

    attachment
    |> Ash.Query.filter(post_id == ^post.id)
    |> Ash.read!(action: :read_attachments, authorize?: false)
  end

  # The result of `fun`, and the queries it ran in this process that lock
  # rows of `posts`
  defp with_record_locks(fun) do
    handler = {__MODULE__, make_ref()}
    event = [:ash_storage, :test_repo, :query]
    :ok = :telemetry.attach(handler, event, &__MODULE__.report_lock/4, self())

    try do
      result = fun.()
      {result, received_locks()}
    after
      :telemetry.detach(handler)
    end
  end

  def report_lock(_event, _measurements, %{query: query}, test) do
    if self() == test and query =~ ~s(FROM "posts") and query =~ "FOR UPDATE",
      do: send(test, {:record_lock, query})
  end

  defp received_locks do
    receive do
      {:record_lock, query} -> [query | received_locks()]
    after
      0 -> []
    end
  end

  # #82: two attaches to one has_one. They need real commits, so each runs
  # on a separate connection, outside the sandbox, and the rows are deleted
  # afterwards. The first runs inside a transaction of the caller's, which
  # holds the post's row lock until the test lets it commit; the second
  # waits for that lock, then replaces the first's file. Both succeed, and
  # once the purge jobs ran one row and its blob's files are left.
  test "two attaches to one has_one replace one another in turn and leave one row" do
    post = Sandbox.unboxed_run(TestRepo, fn -> post!(PgPost) end)
    test = self()

    try do
      first =
        Task.async(fn ->
          Sandbox.unboxed_run(TestRepo, fn ->
            unwrap(
              TestRepo.transaction(fn ->
                result = Operations.attach(post, :cover_image, "one", filename: "1.bin")
                send(test, {:attached, Locks.backend_pid()})

                receive do
                  :commit -> result
                end
              end)
            )
          end)
        end)

      assert_receive {:attached, holder}, 30_000

      second =
        Task.async(fn ->
          Sandbox.unboxed_run(TestRepo, fn ->
            send(test, {:attaching, Locks.backend_pid()})
            Operations.attach(post, :cover_image, "two", filename: "2.bin")
          end)
        end)

      assert_receive {:attaching, waiter}, 30_000
      assert Locks.await_blocked_by(holder) == waiter

      send(first.pid, :commit)
      results = Task.await_many([first, second], 30_000)
      Process.put(:race_blobs, for({:ok, %{blob: blob}} <- results, do: blob.id))

      assert [{:ok, _}, {:ok, %{blob: kept}}] = results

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
      assert blob_id == kept.id
      assert [^blob_id] = for(%{variant_of_blob_id: nil, id: id} <- blobs, do: id)
      assert Enum.sort(Store.list_keys()) == Enum.sort(Enum.map(blobs, & &1.key))
    after
      cleanup(post, Process.get(:race_blobs, []))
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
