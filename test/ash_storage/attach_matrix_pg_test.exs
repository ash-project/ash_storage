defmodule AshStorage.AttachMatrixPgTest do
  # The Postgres half of `attach_matrix_test.exs`: background jobs, foreign
  # keys and transactions. It runs once over the plain resources, once over
  # resources whose blob and attachment rows allow nothing but AshStorage's and
  # AshOban's calls, where the jobs run under policies, and once over
  # resources whose primary read returns nothing.
  use AshStorage.RepoCase,
    async: false,
    parameterize: [
      %{config: :plain},
      %{config: :deny},
      %{config: :empty_read},
      %{config: :polymorphic}
    ]

  use Oban.Testing, repo: AshStorage.TestRepo

  import ExUnit.CaptureLog

  require Ash.Query

  import AshStorage.Test.Helpers,
    only: [
      direct_upload!: 4,
      drain: 2,
      drain: 3,
      plug_upload: 3,
      signed_id: 4,
      update_with_blob: 4,
      worker: 2
    ]

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store

  alias AshStorage.Test.{
    KnownGap,
    PgAttachment,
    PgBlob,
    PgPolymorphicAttachment,
    PgPolymorphicPost,
    PgPost
  }

  # Blob and attachment rows that allow nothing but the library's and AshOban's
  # calls, and a host that requires an actor
  defmodule Deny do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      policies: :deny,
      host: AshStorage.AttachMatrixPgTest.Deny.Post,
      oban: [triggers: [:purge_blob, :generate_variant, :run_pending_analyzers]]

    defmodule Post do
      @moduledoc false
      use AshStorage.Test.PgPostResource,
        storage:
          {AshStorage.AttachMatrixPgTest.Deny.Blob, AshStorage.AttachMatrixPgTest.Deny.Attachment},
        policies: :deny
    end
  end

  # Blob and attachment resources whose primary read returns no rows, so that
  # anything the library read through it would be missing
  defmodule EmptyRead do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      primary_read: :nothing,
      host: AshStorage.AttachMatrixPgTest.EmptyRead.Post,
      oban: [triggers: [:purge_blob, :generate_variant, :run_pending_analyzers]]

    defmodule Post do
      @moduledoc false
      use AshStorage.Test.PgPostResource,
        storage:
          {AshStorage.AttachMatrixPgTest.EmptyRead.Blob,
           AshStorage.AttachMatrixPgTest.EmptyRead.Attachment}
    end
  end

  # Cells that fail today, with the issue that explains them. A listed cell
  # fails the suite once it passes.
  @gaps %{}

  @entries [:action, :file_argument, :direct_upload]
  @analyzer "test_analyzer"

  setup %{config: config} do
    %{m: configuration(config)}
  end

  # `:rows` and `:attachment_rows` are `:inspect` for reads of blob and of
  # attachment rows, through the library's reads, which work whatever the
  # primary read returns
  defp configuration(:plain) do
    %{
      post: PgPost,
      blob: PgBlob,
      attachment: PgAttachment,
      caller: [],
      inspect: [],
      rows: [action: :read_blobs],
      attachment_rows: [action: :read_attachments]
    }
  end

  defp configuration(:deny) do
    %{
      post: Deny.Post,
      blob: Deny.Blob,
      attachment: Deny.Attachment,
      caller: [actor: %{id: "actor"}],
      inspect: [authorize?: false],
      rows: [authorize?: false, action: :read_blobs],
      attachment_rows: [authorize?: false, action: :read_attachments]
    }
  end

  # `PgBlob` under a polymorphic attachment resource with a table of its own
  defp configuration(:polymorphic) do
    %{
      post: PgPolymorphicPost,
      blob: PgBlob,
      attachment: PgPolymorphicAttachment,
      caller: [],
      inspect: [],
      rows: [action: :read_blobs],
      attachment_rows: [action: :read_attachments]
    }
  end

  defp configuration(:empty_read) do
    %{
      post: EmptyRead.Post,
      blob: EmptyRead.Blob,
      attachment: EmptyRead.Attachment,
      caller: [],
      inspect: [],
      rows: [action: :read_blobs],
      attachment_rows: [action: :read_attachments]
    }
  end

  for entry <- @entries do
    describe "through #{entry}" do
      @entry entry

      test "8. an Oban analyzer is marked pending, enqueued, and completes in its job", %{m: m} do
        KnownGap.check(@gaps, {@entry, :oban_analyzer}, fn ->
          {:ok, %{blob: blob}} = attach(m, @entry, post!(m), :report, "one\ntwo")

          blob = Ash.get!(m.blob, blob.id, m.rows)
          assert blob.pending_analyzers
          assert blob.ash_storage["analyzers"][@analyzer]["status"] == "pending"
          assert_enqueued(worker: worker(m.blob, :run_pending_analyzers))

          assert %{failure: 0} = drain(m.blob, :run_pending_analyzers)

          blob = Ash.get!(m.blob, blob.id, m.rows)
          assert blob.ash_storage["analyzers"][@analyzer]["status"] == "complete"
          assert blob.analysis["test_analyzer"]["line_count"] == 2
          refute blob.pending_analyzers
        end)
      end

      test "9. an Oban variant is recorded, enqueued, and generated in its job", %{m: m} do
        KnownGap.check(@gaps, {@entry, :oban_variant}, fn ->
          {:ok, %{blob: blob}} = attach(m, @entry, post!(m), :report, "shout")

          blob = Ash.get!(m.blob, blob.id, m.rows)
          [pending] = Enum.filter(all_variants(blob, m), &(&1.variant_name == "oban_upper"))
          assert {pending.variant_status, pending.state} == {:pending, :pending}
          assert_enqueued(worker: worker(m.blob, :generate_variant))

          # before the job: the eager variant only
          assert [eager] = Ash.load!(blob, :variants, m.rows).variants
          assert eager.variant_name == "eager_upper"
          assert {:ok, "SHOUT"} = Store.download(eager.key, [])

          assert %{failure: 0} = drain(m.blob, :generate_variant)

          variants = Ash.load!(blob, :variants, m.rows).variants
          assert variant = Enum.find(variants, &(&1.variant_name == "oban_upper"))
          assert variant.id == pending.id
          assert {:ok, "SHOUT"} = Store.download(variant.key, [])
        end)
      end

      test "19. replacing a blob that has variants succeeds and leaves nothing behind", %{m: m} do
        KnownGap.check(@gaps, {@entry, :replace_removes_variants}, fn ->
          post = post!(m)
          {:ok, %{blob: old}} = attach(m, :action, post, :cover_image, "old")
          assert [variant] = Ash.load!(old, :variants, m.rows).variants

          assert {:ok, _} = attach(m, @entry, post, :cover_image, "new")

          # the trigger's job removes the marked blob
          assert Ash.get!(m.blob, old.id, m.rows).state == :purging
          assert Store.exists?(old.key)
          assert_enqueued(worker: worker(m.blob, :purge_blob))
          assert %{failure: 0} = drain(m.blob, :purge_blob)

          assert {:error, _} = Ash.get(m.blob, old.id, m.rows)
          assert {:error, _} = Ash.get(m.blob, variant.id, m.rows)
          refute Store.exists?(old.key)
          refute Store.exists?(variant.key)
        end)
      end

      test "20. a later after_action hook that fails keeps the old rows and file", %{m: m} do
        KnownGap.check(@gaps, {@entry, :failed_hook_keeps_old_file}, fn ->
          post = post!(m)
          {:ok, %{blob: old}} = attach(m, :action, post, :cover_image, "old", binary())

          assert {:error, _} =
                   attach(
                     m,
                     @entry,
                     post,
                     :cover_image,
                     "new",
                     binary() ++ [after_action: &fail/2]
                   )

          assert_old_intact(m, post, :cover_image, old)
        end)
      end

      test "21. a failing eager variant of the new file keeps the old rows and file", %{m: m} do
        KnownGap.check(@gaps, {@entry, :failed_variant_keeps_old_file}, fn ->
          post = post!(m)
          {:ok, %{blob: old}} = attach(m, :action, post, :fragile, "old", binary())

          assert {:error, _} = attach(m, @entry, post, :fragile, "FAIL")

          assert_old_intact(m, post, :fragile, old)
        end)
      end

      test "22. the caller's transaction rolling back keeps the old file", %{m: m} do
        KnownGap.check(@gaps, {@entry, :rollback_keeps_old_file}, fn ->
          post = post!(m)
          {:ok, %{blob: old}} = attach(m, :action, post, :cover_image, "old", binary())

          TestRepo.transaction(fn ->
            {:ok, _} = attach(m, @entry, post, :cover_image, "new", binary())
            TestRepo.rollback(:undo)
          end)

          assert_old_intact(m, post, :cover_image, old)
        end)
      end

      test "28. an attach that fails in a later after_action hook removes the blob it uploaded",
           %{m: m} do
        KnownGap.check(@gaps, {@entry, :failed_hook_removes_new_blob}, fn ->
          post = post!(m)

          assert {:error, _} =
                   attach(
                     m,
                     @entry,
                     post,
                     :cover_image,
                     "new",
                     binary() ++ [after_action: &fail/2]
                   )

          assert attachment_rows(m) == []

          if @entry == :direct_upload do
            # a direct upload stays, to be attached again
            assert [blob] = Ash.read!(m.blob, m.rows)
            assert blob.state == :stored
            assert Store.exists?(blob.key)
            assert {:ok, _} = update_with_blob(post, :cover_image, blob, m.caller)
          else
            assert Ash.read!(m.blob, m.rows) == []
            assert Store.list_keys() == []
          end
        end)
      end

      test "31. a failing eager variant leaves no new blob, variant or file", %{m: m} do
        KnownGap.check(@gaps, {@entry, :failed_variant_removes_blob}, fn ->
          post = post!(m)

          assert {:error, _} = attach(m, @entry, post, :fragile, "FAIL")

          assert attachment_rows(m) == []
          blobs = Ash.read!(m.blob, m.rows)

          if @entry == :direct_upload do
            # a direct upload stays, to be attached again, with the variant
            # made before the failure and the failed one, which the next
            # attach tries again
            assert [source] = Enum.filter(blobs, &is_nil(&1.variant_of_blob_id))

            assert blobs
                   |> Kernel.--([source])
                   |> Enum.map(&{&1.variant_name, &1.variant_status})
                   |> Enum.sort() == [{"checked", :failed}, {"upper", :ready}]

            assert source.state == :stored
            assert Store.exists?(source.key)
          else
            assert blobs == []
            assert Store.list_keys() == []
          end
        end)
      end
    end
  end

  for entry <- [:action, :file_argument] do
    describe "through #{entry}, a failed attach" do
      @entry entry

      test "29. that fails in the link leaves no blob and no file", %{m: m} do
        KnownGap.check(@gaps, {@entry, :failed_link_removes_blob}, fn ->
          post = post!(m)

          assert {:error, _} =
                   attach(
                     m,
                     @entry,
                     post,
                     :cover_image,
                     "new",
                     binary() ++ [before_action: &mark_blobs(m, &1)]
                   )

          assert Ash.read!(m.blob, m.rows) == []
          assert attachment_rows(m) == []
          assert Store.list_keys() == []
        end)
      end

      test "30. that fails in upload/3 leaves no blob and no file", %{m: m} do
        KnownGap.check(@gaps, {@entry, :failed_upload_removes_blob}, fn ->
          post = post!(m)

          assert {:error, _} = attach(m, @entry, post, :cover_image, "REFUSE", binary())

          assert Ash.read!(m.blob, m.rows) == []
          assert attachment_rows(m) == []
          assert Store.list_keys() == []
        end)
      end

      test "30. that stores the file and returns a bare :ok from upload/3 leaves no blob and no file",
           %{m: m} do
        post = post!(m)

        assert {:error, error} = attach(m, @entry, post, :cover_image, "BARE", binary())
        assert Exception.message(error) =~ "RefusingUploadService.upload/3 returned :ok"

        assert Ash.read!(m.blob, m.rows) == []
        assert attachment_rows(m) == []
        assert Store.list_keys() == []
      end
    end
  end

  describe "removal" do
    test "P1. purge_<name> of a blob with variants succeeds and leaves nothing behind", %{m: m} do
      KnownGap.check(@gaps, {:purge, :removes_variants}, fn ->
        post = post!(m)
        {:ok, %{blob: blob}} = attach(m, :action, post, :cover_image, "shout")
        [variant] = Ash.load!(blob, :variants, m.rows).variants

        assert {:ok, [_]} = Operations.purge(post, :cover_image, m.caller)

        # the trigger's job removes the marked blob
        assert Ash.get!(m.blob, blob.id, m.rows).state == :purging
        assert Store.exists?(blob.key)
        assert_enqueued(worker: worker(m.blob, :purge_blob))
        assert %{failure: 0} = drain(m.blob, :purge_blob)

        assert {:error, _} = Ash.get(m.blob, blob.id, m.rows)
        assert {:error, _} = Ash.get(m.blob, variant.id, m.rows)
        refute Store.exists?(blob.key)
        refute Store.exists?(variant.key)
      end)
    end

    test "P2. purge_<name> keeps a blob another record uses, and the last purge removes it", %{
      m: m
    } do
      KnownGap.check(@gaps, {:purge, :keeps_shared_blob}, fn ->
        post = post!(m)
        other = post!(m)
        {:ok, %{blob: shared}} = attach(m, :action, post, :cover_image, "shared", binary())
        {:ok, _} = update_with_blob(other, :cover_image, shared, m.caller)

        assert {:ok, [_]} = Operations.purge(post, :cover_image, m.caller)
        assert {:ok, _} = Ash.get(m.blob, shared.id, m.rows)
        assert Store.exists?(shared.key)

        assert Ash.load!(other, [cover_image: :blob], m.inspect).cover_image.blob.id ==
                 shared.id

        assert {:ok, [_]} = Operations.purge(other, :cover_image, m.caller)
        assert Ash.get!(m.blob, shared.id, m.rows).state == :purging
        assert Store.exists?(shared.key)
        assert %{failure: 0} = drain(m.blob, :purge_blob)
        assert {:error, _} = Ash.get(m.blob, shared.id, m.rows)
        refute Store.exists?(shared.key)
      end)
    end

    test "P3. a later after_action hook that fails after a purge keeps the rows and file", %{m: m} do
      KnownGap.check(@gaps, {:purge, :failed_hook_keeps_file}, fn ->
        post = post!(m)
        {:ok, %{blob: blob}} = attach(m, :action, post, :cover_image, "kept", binary())

        assert {:error, _} =
                 post
                 |> Ash.Changeset.for_update(:purge_cover_image, %{}, m.caller)
                 |> Ash.Changeset.after_action(&fail/2)
                 |> Ash.update()

        assert_old_intact(m, post, :cover_image, blob)
      end)
    end

    test "P4. the caller's transaction rolling back after a purge keeps the file", %{m: m} do
      KnownGap.check(@gaps, {:purge, :rollback_keeps_file}, fn ->
        post = post!(m)
        {:ok, %{blob: blob}} = attach(m, :action, post, :cover_image, "kept", binary())

        TestRepo.transaction(fn ->
          {:ok, [_]} = Operations.purge(post, :cover_image, m.caller)
          TestRepo.rollback(:undo)
        end)

        assert_old_intact(m, post, :cover_image, blob)
      end)
    end

    test "P7. an asynchronous host destroy marks the blob, and :purge_blob removes its variants",
         %{m: m} do
      KnownGap.check(@gaps, {:host_destroy, :removes_variants}, fn ->
        post = post!(m)
        {:ok, %{blob: blob}} = attach(m, :action, post, :cover_image, "shout")
        [variant] = Ash.load!(blob, :variants, m.rows).variants

        Ash.destroy!(post, m.caller)

        marked = Ash.get!(m.blob, blob.id, m.rows)
        assert marked.state == :purging
        assert Store.exists?(blob.key)

        assert_enqueued(worker: worker(m.blob, :purge_blob))
        assert %{failure: 0} = drain(m.blob, :purge_blob)

        assert {:error, _} = Ash.get(m.blob, blob.id, m.rows)
        assert {:error, _} = Ash.get(m.blob, variant.id, m.rows)
        refute Store.exists?(blob.key)
        refute Store.exists?(variant.key)
      end)
    end

    test "P8. an asynchronous host destroy does not mark a blob another record uses", %{m: m} do
      KnownGap.check(@gaps, {:host_destroy, :keeps_shared_blob}, fn ->
        post = post!(m)
        other = post!(m)
        {:ok, %{blob: shared}} = attach(m, :action, post, :cover_image, "shared", binary())
        {:ok, _} = update_with_blob(other, :cover_image, shared, m.caller)

        Ash.destroy!(post, m.caller)

        assert Ash.get!(m.blob, shared.id, m.rows).state == :stored
        assert Store.exists?(shared.key)
      end)
    end

    test "P10. :purge_blob keeps the rows when the file cannot be deleted", %{m: m} do
      KnownGap.check(@gaps, {:purge_blob, :delete_fails}, fn ->
        post = post!(m)
        {:ok, %{blob: blob}} = attach(m, :action, post, :cover_image, "stuck", binary())
        {:ok, _} = Operations.detach(post, :cover_image, m.caller)

        blob =
          Ash.Seed.update!(blob, %{
            service_name: "failing_delete",
            state: :purging
          })

        AshOban.run_trigger(blob, :purge_blob)
        assert %{failure: 1} = drain(m.blob, :purge_blob)

        assert {:ok, _} = Ash.get(m.blob, blob.id, m.rows)
        assert Store.exists?(blob.key)

        # The retry, once the file can be deleted, removes both
        Ash.Seed.update!(blob, %{service_name: "test"})
        assert %{success: 1} = drain(m.blob, :purge_blob, with_scheduled: true)
        assert {:error, _} = Ash.get(m.blob, blob.id, m.rows)
        refute Store.exists?(blob.key)
      end)
    end

    test "P11. a purge inside the caller's transaction logs no transaction hook warning", %{m: m} do
      KnownGap.check(@gaps, {:purge, :nested_without_warning}, fn ->
        post = post!(m)
        {:ok, _} = attach(m, :action, post, :cover_image, "gone", binary())

        log =
          capture_log(fn ->
            {:ok, {:ok, [_]}} =
              TestRepo.transaction(fn -> Operations.purge(post, :cover_image, m.caller) end)
          end)

        refute log =~ "after_transaction"
      end)
    end
  end

  # -- Helpers --

  defp post!(m), do: Ash.create!(m.post, %{title: "matrix"}, m.caller)

  # Content that no variant of these attachments accepts, so that the old blob
  # has no variant rows for the foreign key to trip over.
  defp binary, do: [content_type: "application/octet-stream"]

  # How an attachment row names `post` under `name`, as the library writes it
  defp owner_keys(post, name) do
    {:ok, target} = AshStorage.Pipeline.resolve(post.__struct__, name)
    AshStorage.Pipeline.Owner.keys(target, post)
  end

  defp fail(_changeset, _record), do: {:error, "a later hook failed"}

  # Marks every blob for purge, as a concurrent purge would, so that the
  # link refuses the new one
  defp mark_blobs(m, changeset) do
    for blob <- Ash.read!(m.blob, m.rows), do: Ash.Seed.update!(blob, %{state: :purging})
    changeset
  end

  defp attachment_rows(m), do: Ash.read!(m.attachment, m.attachment_rows)

  # Every variant row of `blob`, ready or not
  defp all_variants(blob, m) do
    m.blob
    |> Ash.Query.filter(variant_of_blob_id == ^blob.id)
    |> Ash.read!(m.rows)
  end

  defp assert_old_intact(m, post, name, old) do
    assert [%{blob_id: blob_id}] =
             m.attachment
             |> Ash.Query.filter(^owner_keys(post, name))
             |> Ash.read!(m.attachment_rows)

    assert blob_id == old.id
    assert {:ok, _} = Ash.get(m.blob, old.id, m.rows)
    assert Store.exists?(old.key)
  end

  # Attaches `content` to `record` through `entry`; `:before_action` and
  # `:after_action` add a hook that runs after the entry point's hooks.
  defp attach(m, entry, record, name, content, opts \\ []) do
    content_type = Keyword.get(opts, :content_type, "text/plain")
    filename = "#{name}.txt"

    changeset =
      case entry do
        :action ->
          Ash.Changeset.for_update(
            record,
            :"attach_#{name}",
            %{io: content, filename: filename, content_type: content_type},
            m.caller
          )

        :file_argument ->
          Ash.Changeset.for_update(
            record,
            :"update_#{name}",
            %{name => plug_upload(content, filename, content_type)},
            m.caller
          )

        :direct_upload ->
          blob =
            direct_upload!(
              m.post,
              name,
              content,
              [filename: filename, content_type: content_type] ++ m.caller
            )

          Ash.Changeset.for_update(
            record,
            :"update_#{name}_blob",
            %{:"#{name}_blob_id" => signed_id(blob, m.post, name, m.caller)},
            m.caller
          )
      end

    changeset =
      case opts[:before_action] do
        nil -> changeset
        hook -> Ash.Changeset.before_action(changeset, hook)
      end

    changeset =
      case opts[:after_action] do
        nil -> changeset
        hook -> Ash.Changeset.after_action(changeset, hook)
      end

    with {:ok, record} <- Ash.update(changeset) do
      {:ok,
       %{
         record: record,
         blob: record.__metadata__[:"#{name}_blob"],
         attachment: record.__metadata__[:"#{name}_attachment"]
       }}
    end
  end
end
