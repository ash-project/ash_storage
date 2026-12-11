defmodule AshStorage.DependentPgTest do
  # Destroying a record whose attachments are `dependent: :purge` or `:detach`
  # on Postgres, over the same tables as the Pg* test resources. It works
  # under every rule of the attachment's foreign key to its owner, and with
  # `dependent: false` the rule decides. A test that sets the rule does so
  # inside the sandbox transaction, before it inserts a row.
  use AshStorage.RepoCase, async: false
  use Oban.Testing, repo: AshStorage.TestRepo

  import AshStorage.Test.Helpers, only: [drain: 2, worker: 2]

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.{PgAttachment, PgBlob, PgPost}

  # A blob resource without AshOban, so its purges are synchronous
  defmodule Sync do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.DependentPgTest.SyncPost
  end

  defmodule SyncPost do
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
      blob_resource(AshStorage.DependentPgTest.Sync.Blob)
      attachment_resource(AshStorage.DependentPgTest.Sync.Attachment)

      has_one_attached(:cover_image)
      has_many_attached(:documents, dependent: :detach)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]
    end
  end

  # An attachment the library leaves to the foreign key
  defmodule Kept do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      blob: AshStorage.Test.PgBlob,
      host: AshStorage.DependentPgTest.KeptPost
  end

  defmodule KeptPost do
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
      blob_resource(AshStorage.Test.PgBlob)
      attachment_resource(AshStorage.DependentPgTest.Kept.Attachment)

      has_one_attached(:cover_image, dependent: false)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]
    end
  end

  # Attachment rows that may be read and created but never destroyed
  defmodule LockedAttachment do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: AshPostgres.DataLayer,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshStorage.AttachmentResource]

    postgres do
      table "storage_attachments"
      repo(AshStorage.TestRepo)
    end

    attachment do
      blob_resource(AshStorage.DependentPgTest.Sync.Blob)
      belongs_to_resource(:post, AshStorage.DependentPgTest.LockedPost)
    end

    policies do
      policy action_type(:destroy) do
        forbid_if always()
      end

      policy action_type([:read, :create]) do
        authorize_if always()
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule LockedPost do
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
      blob_resource(AshStorage.DependentPgTest.Sync.Blob)
      attachment_resource(AshStorage.DependentPgTest.LockedAttachment)

      has_one_attached(:cover_image)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]
    end
  end

  @rules ["NO ACTION", "RESTRICT", "CASCADE", "SET NULL"]

  # The owner foreign key the tests' attachment resources share
  defp set_rule(rule) do
    AshStorage.TestRepo.query!("""
    ALTER TABLE storage_attachments
      DROP CONSTRAINT storage_attachments_post_id_fkey,
      ADD CONSTRAINT storage_attachments_post_id_fkey
        FOREIGN KEY (post_id) REFERENCES posts(id) ON DELETE #{rule}
    """)
  end

  # The attachment rows of `blobs`, looked up by blob so that a row whose
  # owner was set to NULL is still found
  defp rows(attachment, blobs) do
    ids = Enum.map(blobs, & &1.id)

    attachment
    |> Ash.Query.filter(blob_id in ^ids)
    |> Ash.read!()
  end

  defp attach!(post, name, content) do
    {:ok, %{blob: blob}} =
      Operations.attach(post, name, content, filename: "f.bin", content_type: "application/x")

    blob
  end

  # A destroy whose later hook fails, after the attachments were unlinked
  defp failing_destroy(post) do
    post
    |> Ash.Changeset.for_destroy(:destroy)
    |> Ash.Changeset.after_action(fn _, _ -> {:error, "a later hook failed"} end)
    |> Ash.destroy()
  end

  describe "dependent: :purge and :detach, under every foreign key rule" do
    for rule <- @rules do
      test "a synchronous purge and a detach on #{rule}" do
        set_rule(unquote(rule))
        post = Ash.create!(SyncPost, %{title: "sync"})
        cover = attach!(post, :cover_image, "cover")
        document = attach!(post, :documents, "document")

        assert :ok = Ash.destroy(post)

        assert [] = rows(Sync.Attachment, [cover, document])
        assert {:error, _} = Ash.get(Sync.Blob, cover.id)
        refute Store.exists?(cover.key)
        assert {:ok, _} = Ash.get(Sync.Blob, document.id)
        assert Store.exists?(document.key)
      end

      test "an asynchronous purge and a detach on #{rule}" do
        set_rule(unquote(rule))
        post = Ash.create!(PgPost, %{title: "async"})
        cover = attach!(post, :cover_image, "cover")
        document = attach!(post, :documents, "document")

        assert :ok = Ash.destroy(post)

        assert [] = rows(PgAttachment, [cover, document])
        assert Ash.get!(PgBlob, cover.id).state == :purging
        assert Store.exists?(cover.key)
        assert Ash.get!(PgBlob, document.id).state == :stored
      end
    end
  end

  describe "dependent: false leaves the rows to the foreign key" do
    for rule <- ["NO ACTION", "RESTRICT"] do
      test "#{rule} refuses the destroy" do
        set_rule(unquote(rule))
        post = Ash.create!(KeptPost, %{title: "kept"})
        blob = attach!(post, :cover_image, "kept")

        assert {:error, error} = Ash.destroy(post)
        assert Exception.message(error) =~ "would leave records behind"

        assert [%{blob_id: blob_id}] = rows(Kept.Attachment, [blob])
        assert blob_id == blob.id
      end
    end

    test "CASCADE removes the rows and leaves the blob and its file" do
      set_rule("CASCADE")
      post = Ash.create!(KeptPost, %{title: "kept"})
      blob = attach!(post, :cover_image, "kept")

      assert :ok = Ash.destroy(post)

      assert [] = rows(Kept.Attachment, [blob])
      assert {:ok, _} = Ash.get(PgBlob, blob.id)
      assert Store.exists?(blob.key)
    end

    test "SET NULL leaves a row without an owner, the blob and its file" do
      set_rule("SET NULL")
      post = Ash.create!(KeptPost, %{title: "kept"})
      blob = attach!(post, :cover_image, "kept")

      assert :ok = Ash.destroy(post)

      assert [orphan] = Kept.Attachment |> Ash.Query.filter(blob_id == ^blob.id) |> Ash.read!()
      assert is_nil(orphan.post_id)
      assert {:ok, _} = Ash.get(PgBlob, blob.id)
      assert Store.exists?(blob.key)
    end
  end

  describe "the synchronous purge" do
    test "a destroy that fails in a later hook keeps the rows and the file" do
      set_rule("NO ACTION")
      post = Ash.create!(SyncPost, %{title: "kept"})
      blob = attach!(post, :cover_image, "kept")

      assert {:error, _} = failing_destroy(post)

      assert {:ok, _} = Ash.get(SyncPost, post.id)
      assert [%{blob_id: blob_id}] = rows(Sync.Attachment, [blob])
      assert blob_id == blob.id
      assert {:ok, _} = Ash.get(Sync.Blob, blob.id)
      assert Store.exists?(blob.key)
    end
  end

  describe "an unlink that is refused" do
    test "fails the destroy with the attachment's error and keeps the record" do
      set_rule("NO ACTION")
      post = Ash.create!(LockedPost, %{title: "locked"})
      blob = attach!(post, :cover_image, "locked")

      assert {:error, %Ash.Error.Forbidden{errors: errors}} = Ash.destroy(post)
      assert Enum.any?(errors, &match?(%Ash.Error.Forbidden.Policy{}, &1))

      assert {:ok, _} = Ash.get(LockedPost, post.id)
      assert [_] = rows(LockedAttachment, [blob])
      assert Store.exists?(blob.key)
    end
  end

  # A blob resource with two triggers on `:purge_blob`: the application's,
  # declared first, and the one named `:purge_blob`, which the library's
  # jobs go on
  defmodule Swept do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage.BlobResource, AshOban]

    postgres do
      table "storage_blobs"
      repo(AshStorage.TestRepo)
    end

    blob do
    end

    services do
      service :test, {AshStorage.Service.Test, []}
    end

    oban do
      triggers do
        trigger :sweep_huge do
          action :purge_blob
          read_action :read_blobs
          where expr(byte_size > 1_000_000_000)
          queue(:dependent_pg_swept_sweep_huge)
          scheduler_module_name(AshStorage.DependentPgTest.Swept.SweepHugeScheduler)
          worker_module_name(AshStorage.DependentPgTest.Swept.SweepHugeWorker)
        end

        trigger :purge_blob do
          action :purge_blob
          read_action :read_blobs
          where expr(state == :purging)
          queue(:dependent_pg_swept_purge_blob)
          scheduler_module_name(AshStorage.DependentPgTest.Swept.PurgeBlobScheduler)
          worker_module_name(AshStorage.DependentPgTest.Swept.PurgeBlobWorker)
        end
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule SweptStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      blob: AshStorage.DependentPgTest.Swept,
      host: AshStorage.DependentPgTest.SweptPost
  end

  defmodule SweptPost do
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
      blob_resource(AshStorage.DependentPgTest.Swept)
      attachment_resource(AshStorage.DependentPgTest.SweptStorage.Attachment)

      has_one_attached(:cover_image)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]
    end
  end

  # A blob resource with AshOban whose only trigger on `:purge_blob` has
  # another name
  defmodule Renamed do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage.BlobResource, AshOban]

    postgres do
      table "storage_blobs"
      repo(AshStorage.TestRepo)
    end

    blob do
    end

    services do
      service :test, {AshStorage.Service.Test, []}
    end

    oban do
      triggers do
        trigger :sweep_huge do
          action :purge_blob
          read_action :read_blobs
          where expr(state == :purging)
          queue(:dependent_pg_renamed_sweep_huge)
          scheduler_module_name(AshStorage.DependentPgTest.Renamed.SweepHugeScheduler)
          worker_module_name(AshStorage.DependentPgTest.Renamed.SweepHugeWorker)
        end
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule RenamedStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      blob: AshStorage.DependentPgTest.Renamed,
      host: AshStorage.DependentPgTest.RenamedPost
  end

  defmodule RenamedPost do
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
      blob_resource(AshStorage.DependentPgTest.Renamed)
      attachment_resource(AshStorage.DependentPgTest.RenamedStorage.Attachment)

      has_one_attached(:cover_image)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]
    end
  end

  describe "the asynchronous purge" do
    test "marks the blob and enqueues its job; the job removes the file" do
      set_rule("NO ACTION")
      post = Ash.create!(PgPost, %{title: "async"})
      blob = attach!(post, :cover_image, "gone")

      assert :ok = Ash.destroy(post)

      assert Ash.get!(PgBlob, blob.id).state == :purging
      assert_enqueued(worker: worker(PgBlob, :purge_blob))
      assert Store.exists?(blob.key)

      assert %{success: 1, failure: 0} = drain(PgBlob, :purge_blob)
      assert {:error, _} = Ash.get(PgBlob, blob.id)
      refute Store.exists?(blob.key)
    end

    test "goes on the trigger named :purge_blob, not another on that action" do
      set_rule("NO ACTION")
      post = Ash.create!(SweptPost, %{title: "swept"})
      blob = attach!(post, :cover_image, "gone")

      assert :ok = Ash.destroy(post)

      assert Ash.get!(Swept, blob.id).state == :purging
      assert [job] = all_enqueued()
      assert job.worker == inspect(worker(Swept, :purge_blob))

      assert %{success: 1, failure: 0} = drain(Swept, :purge_blob)
      assert {:error, _} = Ash.get(Swept, blob.id)
      refute Store.exists?(blob.key)
    end

    test "a destroy that fails in a later hook leaves no mark and no job" do
      set_rule("NO ACTION")
      post = Ash.create!(PgPost, %{title: "async"})
      blob = attach!(post, :cover_image, "kept")

      assert {:error, _} = failing_destroy(post)

      assert Ash.get!(PgBlob, blob.id).state == :stored
      refute_enqueued(worker: worker(PgBlob, :purge_blob))
      assert [_] = rows(PgAttachment, [blob])
    end
  end

  describe "bulk destroys" do
    setup do
      set_rule("NO ACTION")
      posts = for title <- ["a", "b"], do: Ash.create!(SyncPost, %{title: title})
      blobs = for post <- posts, do: attach!(post, :cover_image, "bulk")
      ids = Enum.map(posts, & &1.id)

      %{blobs: blobs, ids: ids, query: Ash.Query.filter(SyncPost, id in ^ids)}
    end

    test "the stream strategy runs the change for each record", %{blobs: blobs, query: query} do
      assert %Ash.BulkResult{status: :success} =
               Ash.bulk_destroy(query, :destroy, %{}, strategy: :stream, return_errors?: true)

      assert [] = Ash.read!(query)

      for blob <- blobs do
        assert {:error, _} = Ash.get(Sync.Blob, blob.id)
        refute Store.exists?(blob.key)
      end
    end

    # The change's before_action hook cannot run in a single statement, so
    # Ash refuses these strategies rather than skip it
    for strategy <- [:atomic, :atomic_batches] do
      test "the #{strategy} strategy is refused and removes nothing",
           %{blobs: blobs, ids: ids, query: query} do
        assert %Ash.BulkResult{status: :error, errors: [error]} =
                 Ash.bulk_destroy(query, :destroy, %{},
                   strategy: unquote(strategy),
                   return_errors?: true
                 )

        assert Exception.message(error) =~ "added `before_action` hooks"
        assert length(Ash.read!(query)) == 2
        assert length(Ash.read!(Ash.Query.filter(Sync.Attachment, post_id in ^ids))) == 2
        assert Enum.all?(blobs, &Store.exists?(&1.key))
      end
    end
  end

  # A blob resource with AshOban, and a trigger for analyzers only
  defmodule AnalyzersOnly do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.DependentPgTest.AnalyzersOnlyPost,
      oban: [triggers: [:run_pending_analyzers]]
  end

  defmodule AnalyzersOnlyPost do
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
      blob_resource(AshStorage.DependentPgTest.AnalyzersOnly.Blob)
      attachment_resource(AshStorage.DependentPgTest.AnalyzersOnly.Attachment)

      has_one_attached(:cover_image)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]
    end
  end

  test "without a trigger named :purge_blob the destroy purges at once, AshOban or not" do
    post = Ash.create!(AnalyzersOnlyPost, %{title: "gone"})
    {:ok, %{blob: blob}} = Operations.attach(post, :cover_image, "gone", filename: "gone.bin")

    assert :ok = Ash.destroy(post)

    assert {:error, _} = Ash.get(AnalyzersOnly.Blob, blob.id)
    refute AshStorage.Service.Test.exists?(blob.key)
    assert all_enqueued() == []
  end

  test "a trigger on :purge_blob under another name leaves the purge at once" do
    post = Ash.create!(RenamedPost, %{title: "gone"})
    {:ok, %{blob: blob}} = Operations.attach(post, :cover_image, "gone", filename: "gone.bin")

    assert :ok = Ash.destroy(post)

    assert {:error, _} = Ash.get(Renamed, blob.id)
    refute AshStorage.Service.Test.exists?(blob.key)
    assert all_enqueued() == []
  end

  test "a destroy in the caller's transaction that fails later keeps the rows and the file" do
    post = Ash.create!(SyncPost, %{title: "kept"})
    {:ok, %{blob: blob}} = Operations.attach(post, :cover_image, "kept", filename: "kept.bin")

    TestRepo.transaction(fn ->
      post
      |> Ash.Changeset.for_destroy(:destroy)
      |> Ash.Changeset.after_action(fn _, _ -> {:error, "a later hook failed"} end)
      |> Ash.destroy()
    end)

    assert {:ok, _} = Ash.get(SyncPost, post.id)
    assert Ash.load!(post, :cover_image).cover_image.blob_id == blob.id
    assert {:ok, _} = Ash.get(Sync.Blob, blob.id)
    assert AshStorage.Service.Test.exists?(blob.key)
  end

  test "the destroyed record carries no private metadata" do
    post = Ash.create!(SyncPost, %{title: "meta"})
    {:ok, _} = Operations.attach(post, :cover_image, "gone", filename: "gone.bin")

    assert {:ok, destroyed} = Ash.destroy(post, return_destroyed?: true)
    refute Map.has_key?(destroyed.__metadata__, :__ash_storage_marked__)
  end
end
