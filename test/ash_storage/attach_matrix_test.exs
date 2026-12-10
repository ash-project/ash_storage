defmodule AshStorage.AttachMatrixTest do
  # One behaviour per test, run through each way of attaching a file: the
  # generated `attach_<name>` action (`:action`), a file argument
  # (`:file_argument`) and a direct upload (`:direct_upload`). The whole matrix
  # runs once per resource configuration in `AshStorage.Test.MatrixConfig`.
  use AshStorage.StorageCase,
    async: false,
    parameterize: Enum.map(AshStorage.Test.MatrixConfig.names(), &%{config: &1})

  import ExUnit.CaptureLog

  require Ash.Query

  import AshStorage.Test.Helpers,
    only: [
      direct_upload!: 4,
      plug_upload: 2,
      plug_upload: 3,
      signed_id: 4,
      update_with_blob: 4
    ]

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.{KnownGap, MatrixConfig}

  # Cells that fail today under every configuration, with the issue that
  # explains them. A listed cell fails the suite once it passes.
  @gaps %{}

  @entries [:action, :file_argument, :direct_upload]
  @analyzer to_string(AshStorage.Test.TestAnalyzer)
  @failing_analyzer to_string(AshStorage.Test.FailingAnalyzer)

  setup %{config: config} do
    %{m: MatrixConfig.build(config)}
  end

  for entry <- @entries do
    describe "through #{entry}" do
      @entry entry

      test "1. stores the blob, the attachment row and the file", %{m: m} do
        KnownGap.check(gaps(m), {@entry, :stores}, fn ->
          post = post!(m)

          assert {:ok, %{record: record, blob: blob, attachment: attachment}} =
                   attach(m, @entry, post, :plain, "hello")

          assert blob.filename == "plain.txt"
          assert attachment.blob_id == blob.id
          # a direct upload's blob is confirmed by the attach, and every
          # checksum is stored with its algorithm
          stored = Ash.get!(m.blob, blob.id, m.rows)
          assert stored.state == :stored
          assert stored.checksum == "md5:" <> (:erlang.md5("hello") |> Base.encode64())
          assert {:ok, "hello"} = Store.download(blob.key, [])
          assert Ash.load!(record, [plain: :blob], m.inspect).plain.blob.id == blob.id
        end)
      end

      test "3. an eager analyzer stores its result and completes", %{m: m} do
        KnownGap.check(gaps(m), {@entry, :eager_analyzer}, fn ->
          {:ok, %{blob: blob}} = attach(m, @entry, post!(m), :doc, "one\ntwo")

          blob = Ash.get!(m.blob, blob.id, m.rows)
          assert blob.analyzers[@analyzer]["status"] == "complete"
          assert blob.metadata["line_count"] == 2
        end)
      end

      test "4. write_attributes are on the host record after the same write", %{m: m} do
        KnownGap.check(gaps(m), {@entry, :write_attributes}, fn ->
          post = post!(m)
          {:ok, %{record: record}} = attach(m, @entry, post, :doc, "one\ntwo\nthree")

          assert record.lines == 3
          assert Ash.get!(m.post, post.id, m.inspect).lines == 3
        end)
      end

      test "5. a failing analyzer is marked as error and the attach succeeds", %{m: m} do
        KnownGap.check(gaps(m), {@entry, :failing_analyzer}, fn ->
          assert {:ok, %{blob: blob}} = attach(m, @entry, post!(m), :doc, "data")

          blob = Ash.get!(m.blob, blob.id, m.rows)
          assert blob.analyzers[@failing_analyzer]["status"] == "error"
        end)
      end

      test "6. a failing analyzer's reason is on the blob and in the log", %{m: m} do
        KnownGap.check(gaps(m), {@entry, :analyzer_error_reason}, fn ->
          post = post!(m)

          log =
            capture_log(fn ->
              assert {:ok, %{blob: blob}} = attach(m, @entry, post, :doc, "data")
              send(self(), {:blob, blob})
            end)

          assert_received {:blob, blob}
          blob = Ash.get!(m.blob, blob.id, m.rows)
          assert blob.analyzers[@failing_analyzer]["error"] == ":analysis_failed"
          assert log =~ "FailingAnalyzer"
        end)
      end

      test "7. an eager variant is generated, and skipped when it does not accept the type", %{
        m: m
      } do
        KnownGap.check(gaps(m), {@entry, :eager_variant}, fn ->
          {:ok, %{blob: blob}} = attach(m, @entry, post!(m), :doc, "shout")

          assert [variant] = Ash.load!(blob, :variants, m.rows).variants
          assert variant.variant_name == "upper"
          assert variant.state == :stored
          assert "md5:" <> _ = variant.checksum
          assert {:ok, "SHOUT"} = Store.download(variant.key, [])

          assert {:ok, %{blob: binary}} =
                   attach(m, @entry, post!(m), :doc, "raw",
                     content_type: "application/octet-stream"
                   )

          assert [] = Ash.load!(binary, :variants, m.rows).variants
        end)
      end

      test "10. a has_one on an update loses its old attachment, blob and file", %{m: m} do
        KnownGap.check(gaps(m), {@entry, :update_replaces}, fn ->
          post = post!(m)
          {:ok, %{blob: old}} = attach(m, @entry, post, :plain, "old")
          {:ok, %{blob: new}} = attach(m, @entry, post, :plain, "new")

          assert [attachment] = attachments(m, post, :plain)
          assert attachment.blob_id == new.id
          assert {:ok, "new"} = Store.download(new.key, [])
          assert {:error, _} = Ash.get(m.blob, old.id, m.rows)
          refute Store.exists?(old.key)
        end)
      end

      test "12. a has_many appends", %{m: m} do
        KnownGap.check(gaps(m), {@entry, :has_many_appends}, fn ->
          post = post!(m)
          {:ok, %{blob: one}} = attach(m, @entry, post, :files, "one")
          {:ok, %{blob: two}} = attach(m, @entry, post, :files, "two")

          assert Enum.sort([one.id, two.id]) ==
                   m |> attachments(post, :files) |> Enum.map(& &1.blob_id) |> Enum.sort()

          assert Store.exists?(one.key)
          assert Store.exists?(two.key)
        end)
      end

      test "14. a create with its first file puts the blob and attachment on the result",
           %{m: m} do
        KnownGap.check(gaps(m), {@entry, :create_first_file}, fn ->
          assert {:ok, %{record: post, blob: blob, attachment: attachment}} =
                   create_with(m, @entry, "hello")

          assert attachment.blob_id == blob.id
          assert Store.exists?(blob.key)
          assert [row] = attachments(m, post, :doc)
          assert row.id == attachment.id
        end)
      end

      test "19. replacing a blob that has variants leaves nothing behind", %{m: m} do
        KnownGap.check(gaps(m), {@entry, :replace_removes_variants}, fn ->
          post = post!(m)
          {:ok, %{blob: old}} = attach(m, :action, post, :doc, "old")
          assert [variant] = Ash.load!(old, :variants, m.rows).variants

          assert {:ok, _} = attach(m, @entry, post, :doc, "new")

          assert {:error, _} = Ash.get(m.blob, old.id, m.rows)
          assert {:error, _} = Ash.get(m.blob, variant.id, m.rows)
          refute Store.exists?(old.key)
          refute Store.exists?(variant.key)
        end)
      end

      test "21. a failing eager variant of the new file keeps the old file", %{m: m} do
        KnownGap.check(gaps(m), {@entry, :failed_variant_keeps_old_file}, fn ->
          post = post!(m)

          {:ok, %{blob: old}} =
            attach(m, :action, post, :fragile, "old", content_type: "application/octet-stream")

          assert {:error, _} = attach(m, @entry, post, :fragile, "FAIL")
          assert Store.exists?(old.key)
        end)
      end

      test "23. a replaced blob that another record uses survives with its file", %{m: m} do
        KnownGap.check(gaps(m), {@entry, :replace_keeps_shared_blob}, fn ->
          post = post!(m)
          other = post!(m)
          {:ok, %{blob: shared}} = attach(m, :action, post, :plain, "shared")
          {:ok, _} = update_with_blob(other, :plain, shared, m.caller)

          assert {:ok, _} = attach(m, @entry, post, :plain, "new")

          assert {:ok, _} = Ash.get(m.blob, shared.id, m.rows)
          assert Store.exists?(shared.key)
          assert Ash.load!(other, [plain: :blob], m.inspect).plain.blob.id == shared.id
        end)
      end

      # Without transactions the link stays, so the blob is the record's
      test "28. an attach that fails in a later after_action hook keeps the blob the record now has",
           %{m: m} do
        KnownGap.check(gaps(m), {@entry, :failed_hook_keeps_linked_blob}, fn ->
          post = post!(m)

          assert {:error, _} = attach(m, @entry, post, :plain, "new", after_action: &fail/2)

          assert [row] = attachments(m, post, :plain)
          blob = Ash.get!(m.blob, row.blob_id, m.rows)
          assert blob.state == :stored
          assert Store.exists?(blob.key)
        end)
      end

      test "31. a failing eager variant leaves no new blob, variant or file", %{m: m} do
        KnownGap.check(gaps(m), {@entry, :failed_variant_removes_blob}, fn ->
          post = post!(m)
          {blobs, keys} = {blob_ids(m), Store.list_keys()}

          assert {:error, _} = attach(m, @entry, post, :fragile, "FAIL")

          assert attachments(m, post, :fragile) == []
          new = Enum.reject(Ash.read!(m.blob, m.rows), &(&1.id in blobs))

          if @entry == :direct_upload do
            # a direct upload stays, to be attached again
            assert [source] = Enum.filter(new, &is_nil(&1.variant_of_blob_id))
            assert source.state == :stored
            assert Store.exists?(source.key)
          else
            assert new == []
            assert Store.list_keys() == keys
          end
        end)
      end
    end
  end

  for entry <- [:action, :file_argument] do
    describe "through #{entry}, a failed attach" do
      @entry entry

      test "29. that fails in the link leaves no blob and no file", %{m: m} do
        KnownGap.check(gaps(m), {@entry, :failed_link_removes_blob}, fn ->
          post = post!(m)
          {blobs, keys} = {blob_ids(m), Store.list_keys()}

          assert {:error, _} =
                   attach(m, @entry, post, :plain, "new", before_action: mark_new_blobs(m, blobs))

          assert blob_ids(m) == blobs
          assert Store.list_keys() == keys
          assert attachments(m, post, :plain) == []
        end)
      end

      test "30. that fails in upload/3 leaves no blob and no file", %{m: m} do
        KnownGap.check(gaps(m), {@entry, :failed_upload_removes_blob}, fn ->
          post = post!(m)
          {blobs, keys} = {blob_ids(m), Store.list_keys()}

          assert {:error, _} = attach(m, @entry, post, :plain, "REFUSE")

          assert blob_ids(m) == blobs
          assert Store.list_keys() == keys
          assert attachments(m, post, :plain) == []
        end)
      end
    end
  end

  describe "through file_argument only" do
    test "2. a nil argument attaches nothing", %{m: m} do
      KnownGap.check(gaps(m), {:file_argument, :nil_argument}, fn ->
        # given as nil, and left out
        for input <- [%{slug: slug(), doc: nil}, %{slug: slug()}] do
          post = Ash.create!(m.post, input, [action: :create_with_doc] ++ m.caller)
          assert Ash.load!(post, :doc, m.inspect).doc == nil
        end

        assert Store.list_keys() == []
      end)
    end

    test "11. a has_one on a create that upserts keeps one attachment row", %{m: m} do
      KnownGap.check(gaps(m), {:file_argument, :upsert_replaces}, fn ->
        slug = slug()

        for content <- ["one", "two"] do
          Ash.create!(
            m.post,
            %{slug: slug, doc: plug_upload(content, "doc.txt")},
            [action: :upsert_with_doc] ++ m.caller
          )
        end

        post = Ash.get!(m.post, [slug: slug], m.inspect)
        assert [_] = attachments(m, post, :doc)
      end)
    end

    test "25. a bulk create where some inputs have no file", %{m: m} do
      KnownGap.check(gaps(m), {:file_argument, :bulk_create}, fn ->
        first = slug()
        second = slug()
        without_file = slug()

        assert %Ash.BulkResult{status: :success, records: records} =
                 Ash.bulk_create(
                   [
                     %{slug: first, doc: plug_upload("one", "doc.txt")},
                     %{slug: without_file},
                     %{slug: second, doc: plug_upload("two", "doc.txt")}
                   ],
                   m.post,
                   :create_with_doc,
                   [return_records?: true, sorted?: true] ++ m.caller
                 )

        assert Enum.map(records, & &1.slug) == [first, without_file, second]

        records =
          Map.new(records, &{&1.slug, Ash.load!(&1, [doc: [blob: :variants]], m.inspect)})

        assert records[without_file].doc == nil

        # each record has the file it was given, and nothing else was stored
        for {slug, content} <- [{first, "one"}, {second, "two"}] do
          assert records[slug].doc.blob.filename == "doc.txt"
          assert {:ok, ^content} = Store.download(records[slug].doc.blob.key, [])
        end

        stored =
          for slug <- [first, second],
              blob = records[slug].doc.blob,
              key <- [blob.key | Enum.map(blob.variants, & &1.key)],
              do: key

        assert Enum.sort(Store.list_keys()) == Enum.sort(stored)
      end)
    end
  end

  describe "through direct_upload only" do
    test "2. a nil argument attaches nothing", %{m: m} do
      KnownGap.check(gaps(m), {:direct_upload, :nil_argument}, fn ->
        # given as nil, and left out
        for input <- [%{slug: slug(), doc_blob_id: nil}, %{slug: slug()}] do
          post = Ash.create!(m.post, input, [action: :create_with_doc_blob] ++ m.caller)
          assert Ash.load!(post, :doc, m.inspect).doc == nil
        end

        assert Store.list_keys() == []
      end)
    end

    test "11. a has_one on a create that upserts keeps one attachment row", %{m: m} do
      KnownGap.check(gaps(m), {:direct_upload, :upsert_replaces}, fn ->
        slug = slug()

        for content <- ["one", "two"] do
          blob = direct_upload!(m.post, :doc, content, m.caller)

          Ash.create!(
            m.post,
            %{slug: slug, doc_blob_id: signed_id(blob, m.post, :doc, m.caller)},
            [action: :upsert_with_doc_blob] ++ m.caller
          )
        end

        post = Ash.get!(m.post, [slug: slug], m.inspect)
        assert [_] = attachments(m, post, :doc)
      end)
    end

    test "13. the attached blob sent again changes nothing and asks the service nothing", %{m: m} do
      KnownGap.check(gaps(m), {:direct_upload, :resend_attached_blob}, fn ->
        post = post!(m)
        {:ok, %{blob: blob}} = attach(m, :direct_upload, post, :plain, "hello")

        # Without the object a `head/2` call fails, so success shows there was none
        Store.delete(blob.key, AshStorage.Service.Context.new([]))

        assert {:ok, _} = update_with_blob(post, :plain, blob, m.caller)
        assert [attachment] = attachments(m, post, :plain)
        assert attachment.blob_id == blob.id
        assert {:ok, _} = Ash.get(m.blob, blob.id, m.rows)
      end)
    end

    test "26. the id of a variant blob, or of a blob marked for purge, is refused", %{m: m} do
      KnownGap.check(gaps(m), {:direct_upload, :refuses_unattachable_blob}, fn ->
        {:ok, %{blob: source}} = attach(m, :action, post!(m), :doc, "shout")
        [variant] = Ash.load!(source, :variants, m.rows).variants

        post = post!(m)
        # No id is signed for a variant; this one is made with the secret
        variant_id = resign(signed_id(source, m.post, :plain, m.caller), variant.id)
        assert {:error, error} = update_with_raw_id(post, :plain, variant_id, m.caller)
        assert Exception.message(error) =~ "is not a valid signed blob id"

        marked = direct_upload!(m.post, :plain, "marked", m.caller)
        marked_id = signed_id(marked, m.post, :plain, m.caller)
        Ash.Seed.update!(marked, %{state: :purging})
        assert {:error, error} = update_with_raw_id(post, :plain, marked_id, m.caller)
        assert Exception.message(error) =~ "is not a valid signed blob id"

        assert attachments(m, post, :plain) == []
      end)
    end

    test "27. the id of a blob attached to another record is refused", %{m: m} do
      KnownGap.check(gaps(m), {:direct_upload, :refuses_foreign_blob}, fn ->
        {:ok, %{blob: blob}} = attach(m, :direct_upload, post!(m), :plain, "theirs")

        post = post!(m)
        assert {:error, error} = update_with_raw_id(post, :plain, to_string(blob.id), m.caller)
        assert Exception.message(error) =~ "is not a valid signed blob id"
        assert attachments(m, post, :plain) == []
      end)
    end
  end

  describe "through action only" do
    test "24. a raw %Plug.Upload{} where an eager analyzer accepts the type", %{m: m} do
      KnownGap.check(gaps(m), {:action, :raw_plug_upload}, fn ->
        upload = plug_upload("one\ntwo", "doc.txt")

        assert {:ok, %{blob: blob}} =
                 Operations.attach(
                   post!(m),
                   :doc,
                   upload,
                   [filename: upload.filename, content_type: upload.content_type] ++ m.caller
                 )

        assert blob.metadata["line_count"] == 2
      end)
    end
  end

  describe "removal" do
    test "P1. purge_<name> of a blob with variants leaves nothing behind", %{m: m} do
      KnownGap.check(gaps(m), {:purge, :removes_variants}, fn ->
        post = post!(m)
        {:ok, %{blob: blob}} = attach(m, :action, post, :doc, "shout")
        [variant] = Ash.load!(blob, :variants, m.rows).variants

        assert {:ok, [_]} = Operations.purge(post, :doc, m.caller)

        assert {:error, _} = Ash.get(m.blob, blob.id, m.rows)
        assert {:error, _} = Ash.get(m.blob, variant.id, m.rows)
        refute Store.exists?(blob.key)
        refute Store.exists?(variant.key)
        assert Store.list_keys() == []
      end)
    end

    test "P2. purge_<name> keeps a blob another record uses, and the last purge removes it", %{
      m: m
    } do
      KnownGap.check(gaps(m), {:purge, :keeps_shared_blob}, fn ->
        post = post!(m)
        other = post!(m)
        {:ok, %{blob: shared}} = attach(m, :action, post, :plain, "shared")
        {:ok, _} = update_with_blob(other, :plain, shared, m.caller)

        assert {:ok, [_]} = Operations.purge(post, :plain, m.caller)
        assert {:ok, _} = Ash.get(m.blob, shared.id, m.rows)
        assert Store.exists?(shared.key)
        assert Ash.load!(other, [plain: :blob], m.inspect).plain.blob.id == shared.id

        assert {:ok, [_]} = Operations.purge(other, :plain, m.caller)
        assert {:error, _} = Ash.get(m.blob, shared.id, m.rows)
        refute Store.exists?(shared.key)
      end)
    end

    test "P5. purge_<name> when the service cannot delete the file", %{m: m} do
      KnownGap.check(gaps(m), {:purge, :delete_fails}, fn ->
        post = post!(m)
        {:ok, %{blob: blob}} = attach(m, :action, post, :plain, "stuck")
        blob = Ash.Seed.update!(blob, %{service_name: AshStorage.Test.FailingDeleteService})

        log = capture_log(fn -> assert {:ok, [_]} = Operations.purge(post, :plain, m.caller) end)

        # one warning for the file, naming the service; the file is still
        # there, and the blob is left for a later purge
        assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ blob.key))
        assert line =~ "FailingDeleteService"
        assert Store.exists?(blob.key)
        assert attachments(m, post, :plain) == []
        marked = Ash.get!(m.blob, blob.id, m.rows)
        assert marked.state == :purging

        Ash.Seed.update!(marked, %{service_name: Store})
        assert {:ok, %{purged: 1}} = Operations.purge_marked(m.blob, m.caller)
        assert {:error, _} = Ash.get(m.blob, blob.id, m.rows)
        refute Store.exists?(blob.key)
      end)
    end

    test "P6. a synchronous host destroy removes variants too", %{m: m} do
      KnownGap.check(gaps(m), {:host_destroy, :removes_variants}, fn ->
        post = post!(m)
        {:ok, %{blob: blob}} = attach(m, :action, post, :doc, "shout")
        [variant] = Ash.load!(blob, :variants, m.rows).variants

        Ash.destroy!(post, m.caller)

        assert {:error, _} = Ash.get(m.blob, blob.id, m.rows)
        assert {:error, _} = Ash.get(m.blob, variant.id, m.rows)
        refute Store.exists?(blob.key)
        refute Store.exists?(variant.key)
      end)
    end

    test "P8. a host destroy keeps a blob another record uses", %{m: m} do
      KnownGap.check(gaps(m), {:host_destroy, :keeps_shared_blob}, fn ->
        post = post!(m)
        other = post!(m)
        {:ok, %{blob: shared}} = attach(m, :action, post, :plain, "shared")
        {:ok, _} = update_with_blob(other, :plain, shared, m.caller)

        Ash.destroy!(post, m.caller)

        assert {:ok, _} = Ash.get(m.blob, shared.id, m.rows)
        assert Store.exists?(shared.key)
      end)
    end

    test "P9. detach_<name> keeps the blob and the file", %{m: m} do
      KnownGap.check(gaps(m), {:detach, :keeps_blob}, fn ->
        post = post!(m)
        {:ok, %{blob: blob}} = attach(m, :action, post, :plain, "kept")

        assert {:ok, [_]} = Operations.detach(post, :plain, m.caller)

        assert attachments(m, post, :plain) == []
        assert {:ok, _} = Ash.get(m.blob, blob.id, m.rows)
        assert Store.exists?(blob.key)
      end)
    end
  end

  # -- Helpers --

  defp gaps(m), do: Map.merge(@gaps, m.gaps)

  defp slug, do: "post-#{System.unique_integer([:positive])}"

  defp post!(m), do: Ash.create!(m.post, %{slug: slug()}, m.caller)

  # Runs `update_<name>_blob` with `id` as it is
  defp update_with_raw_id(record, name, id, opts) do
    record
    |> Ash.Changeset.for_update(:"update_#{name}_blob", %{:"#{name}_blob_id" => id}, opts)
    |> Ash.update()
  end

  # The claims of `signed_id`, signed again with the test secret for the blob `key`
  defp resign(signed_id, key) do
    [_, payload, _] = String.split(signed_id, ".")

    payload
    |> Base.url_decode64!(padding: false)
    |> Jason.decode!()
    |> Map.drop(["p", "i", "e"])
    |> Map.put("b", to_string(key))
    |> AshStorage.Token.sign(AshStorage.Test.Helpers.signing_secret(), purpose: :attach_blob)
  end

  # Attaches `content` to `record` through `entry`, as the configuration's
  # caller, and returns the record with the blob and attachment the entry point
  # reported.
  defp attach(m, entry, record, name, content, opts \\ []) do
    content_type = Keyword.get(opts, :content_type, "text/plain")
    filename = "#{name}.txt"
    hooks = Keyword.take(opts, [:before_action, :after_action])

    case entry do
      :action when hooks == [] ->
        Operations.attach(
          record,
          name,
          content,
          [filename: filename, content_type: content_type] ++ m.caller
        )

      :action ->
        record
        |> Ash.Changeset.for_update(
          :"attach_#{name}",
          %{io: content, filename: filename, content_type: content_type},
          m.caller
        )
        |> with_hooks(hooks)
        |> Ash.update()
        |> entry_result(name)

      :file_argument ->
        record
        |> Ash.Changeset.for_update(
          :"update_#{name}",
          %{name => plug_upload(content, "#{name}.txt", content_type)},
          m.caller
        )
        |> with_hooks(hooks)
        |> Ash.update()
        |> entry_result(name)

      :direct_upload ->
        blob = direct_upload!(m.post, name, content, [content_type: content_type] ++ m.caller)

        record
        |> Ash.Changeset.for_update(
          :"update_#{name}_blob",
          %{:"#{name}_blob_id" => signed_id(blob, m.post, name, m.caller)},
          m.caller
        )
        |> with_hooks(hooks)
        |> Ash.update()
        |> entry_result(name)
        |> reports_prepared(blob)
    end
  end

  # Hooks that run after the entry point's hooks
  defp with_hooks(changeset, hooks) do
    Enum.reduce(hooks, changeset, fn
      {:before_action, hook}, changeset -> Ash.Changeset.before_action(changeset, hook)
      {:after_action, hook}, changeset -> Ash.Changeset.after_action(changeset, hook)
    end)
  end

  defp fail(_changeset, _record), do: {:error, "a later hook failed"}

  defp blob_ids(m), do: m.blob |> Ash.read!(m.rows) |> Enum.map(& &1.id) |> Enum.sort()

  # A hook that marks the blobs that are not in `known` for purge, as a
  # concurrent purge would, so that the link refuses the new one
  defp mark_new_blobs(m, known) do
    fn changeset ->
      for blob <- Ash.read!(m.blob, m.rows), blob.id not in known do
        Ash.Seed.update!(blob, %{state: :purging})
      end

      changeset
    end
  end

  defp entry_result({:ok, record}, name) do
    {:ok,
     %{
       record: record,
       blob: record.__metadata__[:"#{name}_blob"],
       attachment: record.__metadata__[:"#{name}_attachment"]
     }}
  end

  defp entry_result({:error, _} = error, _name), do: error

  # Creates a record with its first file in `:doc`. The generated action needs
  # a record, so `:action` creates one and attaches to it.
  defp create_with(m, :action, content) do
    attach(m, :action, post!(m), :doc, content)
  end

  defp create_with(m, :file_argument, content) do
    m.post
    |> Ash.Changeset.for_create(
      :create_with_doc,
      %{slug: slug(), doc: plug_upload(content, "doc.txt")},
      m.caller
    )
    |> Ash.create()
    |> entry_result(:doc)
  end

  defp create_with(m, :direct_upload, content) do
    blob = direct_upload!(m.post, :doc, content, m.caller)

    m.post
    |> Ash.Changeset.for_create(
      :create_with_doc_blob,
      %{slug: slug(), doc_blob_id: signed_id(blob, m.post, :doc, m.caller)},
      m.caller
    )
    |> Ash.create()
    |> entry_result(:doc)
    |> reports_prepared(blob)
  end

  # A direct upload attaches the blob that was prepared, not another one
  defp reports_prepared({:ok, %{blob: reported}} = result, prepared) do
    assert reported.id == prepared.id
    result
  end

  defp reports_prepared(error, _prepared), do: error

  # Reads the rows directly: loading a has_one relationship hides duplicates.
  # The filter is the one the library writes and matches rows with.
  defp attachments(m, post, name) do
    {:ok, target} = AshStorage.Pipeline.resolve(post.__struct__, name)

    target.attachment_resource
    |> Ash.Query.filter(^AshStorage.Pipeline.Owner.keys(target, post))
    |> Ash.read!(m.attachment_rows)
  end
end
