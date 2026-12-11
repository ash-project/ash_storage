defmodule AshStorage.VariantClaimsPgTest do
  # A variant's row is the claim of the call that generates it: what a claim
  # writes, when another call may take it over, what a failure leaves, and
  # the order of the locks, on real connections where it matters
  use AshStorage.RepoCase, async: false

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Pipeline.{Lock, Scope}
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.{PgBlob, PgPost, RefusingUploadService}
  alias AshStorage.VariantGenerator
  alias Ecto.Adapters.SQL.Sandbox

  # A transform that tells the test it runs and waits for `:go`, when the
  # calling process says so. It fails on the content "FAIL", with a reason of
  # 600 characters on "LONG", and when the calling process says so; it
  # writes the calling process's `:transform_output` instead, when it has one.
  # An output of "NONAME" gets a `nil` filename, which the variant's row does
  # not take.
  defmodule HeldVariant do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def transform(source, dest, opts) do
      if test = Process.get(:hold_for) do
        send(test, {:transforming, opts[:tag], self()})

        receive do
          :go -> :ok
        end
      end

      case {Process.get(:fail_transform), File.read!(source)} do
        {true, _} ->
          {:error, :told_to_fail}

        {_, "FAIL"} ->
          {:error, :refused_content}

        {_, "LONG"} ->
          {:error, String.duplicate("e", 600)}

        {_, content} ->
          output = Process.get(:transform_output) || String.upcase(content)
          File.write!(dest, output)

          if output == "NONAME",
            do: {:ok, %{content_type: "text/plain", filename: nil}},
            else: {:ok, %{content_type: "text/plain"}}
      end
    end
  end

  defp variant(name),
    do: %AshStorage.VariantDefinition{name: name, module: {HeldVariant, tag: name}}

  defp target do
    {:ok, target} = AshStorage.Pipeline.resolve(PgPost, :documents)
    target
  end

  # A blob of an attachment that declares no variant
  defp source!(content \\ "hello") do
    post = Ash.create!(PgPost, %{title: "claims"})

    {:ok, %{blob: blob}} =
      Operations.attach(post, :documents, content,
        filename: "c.txt",
        content_type: "text/plain"
      )

    blob
  end

  defp generate(source, name, mode \\ :read),
    do: VariantGenerator.generate(source, variant(name), target(), %Scope{}, mode)

  # Starts a generation that stops in its transform until the test sends
  # `:go` to the returned pid; with `fail?` the transform then fails
  defp held(source, name, mode \\ :read, fail? \\ false) do
    test = self()

    task =
      Task.async(fn ->
        Process.put(:hold_for, test)
        Process.put(:fail_transform, fail?)
        generate(source, name, mode)
      end)

    assert_receive {:transforming, ^name, pid}, 5_000
    {task, pid}
  end

  defp row(source, name) do
    PgBlob
    |> Ash.Query.filter(variant_of_blob_id == ^source.id and variant_name == ^to_string(name))
    |> Ash.read_one!(action: :read_blobs, authorize?: false)
  end

  # The row as if its last write was `minutes` ago
  defp age!(row, minutes) do
    Ash.Seed.update!(row, %{updated_at: DateTime.add(DateTime.utc_now(), -minutes, :minute)})
  end

  # A ready variant turned into the row of a claimant that uploaded its file
  # and stopped before it finished, `minutes` ago
  defp stopped_claimant!(source, name, minutes) do
    {:ok, ready} = generate(source, name)

    ready
    |> Ash.Seed.update!(%{
      variant_status: :processing,
      state: :pending,
      ash_storage: %{"v" => 1, "variant" => %{"claim" => "stopped"}}
    })
    |> age!(minutes)
  end

  describe "a claim" do
    test "is the row, :processing with a token, a key and a service, until it is ready" do
      source = source!()
      {task, pid} = held(source, :thumb)

      claimed = row(source, :thumb)
      assert {claimed.variant_status, claimed.state} == {:processing, :pending}
      assert %{"variant" => %{"claim" => token}} = claimed.ash_storage
      assert is_binary(token) and byte_size(token) > 16
      assert claimed.service_name == "refusing"
      refute Store.exists?(claimed.key)

      # not served while it is generated
      assert Ash.load!(source, :variants).variants == []

      send(pid, :go)
      assert {:ok, ready} = Task.await(task)

      assert ready.id == claimed.id
      assert ready.key == claimed.key
      assert {ready.variant_status, ready.state} == {:ready, :stored}
      assert ready.ash_storage == %{"v" => 1}
      assert ready.byte_size == 5
      assert {:ok, "HELLO"} = Store.download(ready.key, [])
      assert [%{id: id}] = Ash.load!(source, :variants).variants
      assert id == ready.id
    end

    test "with a live lease is not taken over: the other call gets nothing and uploads nothing" do
      source = source!()
      {task, pid} = held(source, :thumb)
      keys = Store.list_keys()

      for mode <- [:read, :attach, :job] do
        assert {:error, :not_claimable} = generate(source, :thumb, mode)
      end

      assert Store.list_keys() == keys
      send(pid, :go)
      assert {:ok, _} = Task.await(task)
    end

    test "past the variant_timeout is taken over with a new key; the late claimant's file is deleted" do
      source = source!()
      {late, pid} = held(source, :thumb)
      first = source |> row(:thumb) |> age!(16)

      assert {:ok, taken} = generate(source, :thumb)
      assert taken.id == first.id
      refute taken.key == first.key
      assert taken.variant_status == :ready

      # the late claimant uploads, finds the claim gone and deletes its file
      send(pid, :go)
      assert {:error, :claim_lost} = Task.await(late)
      refute Store.exists?(first.key)
      assert Store.exists?(taken.key)
      assert %{variant_status: :ready, key: key} = row(source, :thumb)
      assert key == taken.key
    end

    test "a :pending row is taken by any call, which deletes no key: a pending row has no file" do
      source = source!()
      RefusingUploadService.watch_missing_deletes()

      for mode <- [:read, :attach, :job] do
        name = :"pending_#{mode}"
        {:ok, ready} = generate(source, name)
        :ok = Store.delete(ready.key, AshStorage.Service.Context.new([]))
        Ash.Seed.update!(ready, %{variant_status: :pending, state: :pending})

        assert {:ok, %{variant_status: :ready} = again} = generate(source, name, mode)
        refute again.key == ready.key
      end

      refute_received {:missing_delete, _}
    end

    test "past the variant_timeout, the file of a claimant that stopped after its upload is deleted" do
      source = source!()
      stopped = stopped_claimant!(source, :thumb, 16)
      assert Store.exists?(stopped.key)

      assert {:ok, taken} = generate(source, :thumb)
      refute taken.key == stopped.key
      refute Store.exists?(stopped.key)
    end

    # The caller's transaction may roll back to the earlier claim, whose key
    # must then still hold the file
    test "inside the caller's transaction, a takeover leaves the stopped claimant's file" do
      source = source!()
      stopped = stopped_claimant!(source, :thumb, 16)

      assert {:ok, {:ok, taken}} = Ash.transact(PgBlob, fn -> generate(source, :thumb) end)
      refute taken.key == stopped.key

      # no row names the earlier key any more, and its file stays
      assert Store.exists?(stopped.key)
      assert Store.exists?(taken.key)
      assert %{key: key} = row(source, :thumb)
      assert key == taken.key
    end

    test "a late claimant that finishes while the call that took over still works ends with nothing" do
      source = source!()
      {late, late_pid} = held(source, :thumb)
      first = source |> row(:thumb) |> age!(16)

      {taker, taker_pid} = held(source, :thumb)
      taking = row(source, :thumb)
      refute taking.key == first.key

      send(late_pid, :go)
      assert {:error, :claim_lost} = Task.await(late)
      refute Store.exists?(first.key)

      # the row is still the taker's
      assert %{variant_status: :processing, key: key, ash_storage: state} = row(source, :thumb)
      assert key == taking.key
      assert state["variant"] == taking.ash_storage["variant"]

      send(taker_pid, :go)
      assert {:ok, %{variant_status: :ready, key: ^key}} = Task.await(taker)
    end

    test "a late claimant that fails while the call that took over still works leaves the row" do
      source = source!()
      {late, late_pid} = held(source, :thumb, :read, true)
      source |> row(:thumb) |> age!(16)

      {taker, taker_pid} = held(source, :thumb)
      taking = row(source, :thumb)

      send(late_pid, :go)
      assert {:error, :told_to_fail} = Task.await(late)

      assert %{variant_status: :processing, ash_storage: state} = row(source, :thumb)
      assert state["variant"] == taking.ash_storage["variant"]

      send(taker_pid, :go)
      assert {:ok, %{variant_status: :ready}} = Task.await(taker)
    end

    test "an attach goes on past an eager variant that another call is generating" do
      source = source!()
      test = self()

      # the cover image's eager variant, with the same name and options, held
      held_upper =
        Task.async(fn ->
          Process.put(:hold_for, test)

          VariantGenerator.generate(
            source,
            %AshStorage.VariantDefinition{name: :eager_upper, module: HeldVariant},
            target(),
            %Scope{},
            :read
          )
        end)

      assert_receive {:transforming, nil, pid}, 5_000

      post = Ash.create!(PgPost, %{title: "claims"})
      assert {:ok, _} = AshStorage.Test.Helpers.update_with_blob(post, :cover_image, source)
      assert %{variant_status: :processing} = row(source, :eager_upper)

      send(pid, :go)
      assert {:ok, %{variant_status: :ready}} = Task.await(held_upper)
    end

    test "whose row is purged meanwhile ends without a row, and deletes its upload" do
      source = source!()
      {task, pid} = held(source, :thumb)
      claimed = row(source, :thumb)
      Ash.destroy!(claimed, action: :destroy_blob, authorize?: false)

      send(pid, :go)
      assert {:error, :claim_lost} = Task.await(task)
      refute Store.exists?(claimed.key)
      assert row(source, :thumb) == nil
    end

    test "refuses a source that is itself a variant" do
      source = source!()
      {:ok, variant} = generate(source, :thumb)
      assert {:error, :variant_source} = generate(variant, :thumb)
      assert row(variant, :thumb) == nil
    end
  end

  describe "a failure" do
    test "leaves the row :failed with the reason, and deletes nothing it did not write" do
      source = source!("FAIL")
      keys = Store.list_keys()
      RefusingUploadService.watch_missing_deletes()

      assert {:error, :refused_content} = generate(source, :thumb)

      failed = row(source, :thumb)
      assert {failed.variant_status, failed.state} == {:failed, :pending}
      assert failed.ash_storage["variant"] == %{"error" => ":refused_content"}
      assert Store.list_keys() == keys

      # nor does an attach that tries it again
      assert {:error, :refused_content} = generate(source, :thumb, :attach)
      refute_received {:missing_delete, _}
    end

    test "keeps at most 500 characters of the reason" do
      source = source!("LONG")
      assert {:error, reason} = generate(source, :thumb)
      assert String.length(reason) == 600

      assert row(source, :thumb).ash_storage["variant"]["error"] == String.duplicate("e", 500)
    end

    test "of an upload deletes the key it uploaded to, which may hold part of the file" do
      source = source!("refuse")
      RefusingUploadService.watch_missing_deletes()

      assert {:error, %AshStorage.Error.Denied{reason: 403}} = generate(source, :thumb)
      assert %{variant_status: :failed, key: key} = row(source, :thumb)
      assert_received {:missing_delete, ^key}
    end

    test "of an upload that raises deletes the key it uploaded to" do
      source = source!("raise")
      assert_raise RuntimeError, "the upload raised", fn -> generate(source, :thumb) end

      assert %{variant_status: :failed, key: key} = row(source, :thumb)
      refute Store.exists?(key)
    end

    test "of the row's last write deletes the upload and leaves the row :failed, for an attach to retry" do
      source = source!("noname")
      assert {:error, _} = generate(source, :thumb)

      assert %{variant_status: :failed, key: key, ash_storage: state} = row(source, :thumb)
      refute Store.exists?(key)
      assert state["variant"]["error"] =~ "filename"

      # an attach that declares the variant tries it again; so does a read
      # only once the variant_timeout has passed
      assert {:error, :not_claimable} = generate(source, :thumb, :read)
      assert {:error, _} = generate(source, :thumb, :attach)
      assert %{variant_status: :failed, key: retried} = row(source, :thumb)
      refute retried == key
    end

    test "of the row's last write in a job puts the row back to :pending" do
      source = source!("noname")
      assert {:error, _} = generate(source, :thumb, :job)
      assert %{variant_status: :pending} = row(source, :thumb)
    end

    # The late claimant's row write fails, and while it deletes its upload
    # another call takes the claim over
    test "of the row's last write leaves a claim taken over meanwhile to its new holder" do
      source = source!()
      test = self()

      late =
        Task.async(fn ->
          Process.put(:hold_for, test)
          Process.put(:transform_output, "NONAME")
          Process.put(:hold_delete, test)
          generate(source, :thumb)
        end)

      assert_receive {:transforming, :thumb, late_pid}, 5_000
      source |> row(:thumb) |> age!(16)
      send(late_pid, :go)
      assert_receive {:deleting, late_pid}, 5_000

      {taker, taker_pid} = held(source, :thumb)
      taking = row(source, :thumb)

      send(late_pid, :go)
      assert {:error, _} = Task.await(late)

      assert %{variant_status: :processing, ash_storage: state} = row(source, :thumb)
      assert state["variant"] == taking.ash_storage["variant"]

      send(taker_pid, :go)
      assert {:ok, %{variant_status: :ready}} = Task.await(taker)
    end

    # The row's `"variant"` entry broken while the call generates, so that
    # the call raises once its file is uploaded
    test "that raises after the upload deletes the upload" do
      source = source!()
      test = self()

      task =
        Task.async(fn ->
          Process.put(:hold_for, test)

          try do
            generate(source, :thumb)
          rescue
            exception -> {:raised, exception}
          end
        end)

      assert_receive {:transforming, :thumb, pid}, 5_000
      claimed = row(source, :thumb)
      Ash.Seed.update!(claimed, %{ash_storage: %{"v" => 1, "variant" => "broken"}})

      send(pid, :go)
      assert {:raised, _} = Task.await(task)
      assert Store.list_keys() == [source.key]
    end

    test "in a job puts the row back to :pending, for the next attempt" do
      source = source!("FAIL")
      RefusingUploadService.watch_missing_deletes()
      assert {:error, :refused_content} = generate(source, :thumb, :job)
      assert {:error, :refused_content} = generate(source, :thumb, :job)
      refute_received {:missing_delete, _}

      assert %{variant_status: :pending, state: :pending, ash_storage: state} =
               row(source, :thumb)

      assert state["variant"] == %{"error" => ":refused_content"}
    end

    test "is tried again by an attach at once, by a read after the variant_timeout, never by a job" do
      source = source!("FAIL")
      assert {:error, :refused_content} = generate(source, :thumb)

      # a read within the timeout gets nothing, and the URL calculation nil
      assert {:error, :not_claimable} = generate(source, :thumb, :read)
      assert {:error, :not_claimable} = generate(source, :thumb, :job)

      # an attach that declares it tries again, and fails again
      assert {:error, :refused_content} = generate(source, :thumb, :attach)
      failed = row(source, :thumb)
      assert failed.variant_status == :failed

      # past the timeout, a read tries again; a job still does not
      age!(failed, 16)
      assert {:error, :not_claimable} = generate(source, :thumb, :job)
      assert {:error, :refused_content} = generate(source, :thumb, :read)
    end
  end

  test "variant_due holds the pending rows and those claimed past the variant_timeout" do
    source = source!()

    rows =
      for {name, status, minutes} <- [
            {:pending, :pending, 0},
            {:live, :processing, 1},
            {:expired, :processing, 16},
            {:failed, :failed, 60},
            {:ready, :ready, 60},
            {:not_applicable, :not_applicable, 60}
          ],
          into: %{} do
        {:ok, ready} = generate(source, name)

        row =
          ready
          |> Ash.Seed.update!(%{
            variant_status: status,
            state: if(status == :ready, do: :stored, else: :pending)
          })
          |> age!(minutes)

        {name, row}
      end

    due =
      PgBlob
      |> Ash.Query.filter(variant_of_blob_id == ^source.id and variant_due)
      |> Ash.read!(action: :read_blobs, authorize?: false)
      |> Enum.map(& &1.id)
      |> Enum.sort()

    assert due == Enum.sort([rows.pending.id, rows.expired.id])
  end

  describe "on real connections" do
    defp unboxed(fun), do: Sandbox.unboxed_run(TestRepo, fun)

    # Deletes what the test committed: the posts made by `source!/1`, the
    # attachment rows, the sources' variant rows, the sources, their jobs and
    # the files
    defp cleanup(sources) do
      unboxed(fn ->
        for source <- sources do
          id = Ecto.UUID.dump!(source.id)
          TestRepo.query!("DELETE FROM storage_attachments WHERE blob_id = $1", [id])
          AshStorage.Test.Helpers.delete_variant_rows!(TestRepo, source.id)
          TestRepo.query!("DELETE FROM storage_blobs WHERE id = $1", [id])

          TestRepo.query!("DELETE FROM oban_jobs WHERE args -> 'primary_key' ->> 'id' = $1", [
            source.id
          ])
        end

        TestRepo.query!("DELETE FROM posts WHERE title = 'claims'")
      end)

      Store.reset!()
    end

    defp variant_rows(source) do
      unboxed(fn ->
        PgBlob
        |> Ash.Query.filter(variant_of_blob_id == ^source.id)
        |> Ash.read!(action: :read_blobs, authorize?: false)
        |> Enum.map(&{&1.variant_name, &1.variant_status})
        |> Enum.sort()
      end)
    end

    # The rows of the eager variants of `:report` and `:fragile`
    defp eager_rows(source) do
      Enum.filter(variant_rows(source), fn {name, _} ->
        name in ["eager_upper", "upper", "checked"]
      end)
    end

    # Two transactions that each claim a variant of one blob and then lock
    # the blob, as an attach's link step does. The claim inserts a row that
    # references the blob; were the blob not locked first, the second
    # insert's share lock and the first transaction's lock would deadlock.
    test "two claims of one blob's variants in transactions that then lock the blob both commit" do
      source = unboxed(fn -> source!() end)
      test = self()

      in_transaction = fn name, hold? ->
        Task.async(fn ->
          unboxed(fn ->
            if hold?, do: Process.put(:hold_for, test)

            Ash.transact(PgBlob, fn ->
              {:ok, _} = generate(source, name, :attach)
              {:ok, _} = Lock.blob(source, %Scope{})
              :done
            end)
          end)
        end)
      end

      try do
        first = in_transaction.(:first, true)
        assert_receive {:transforming, :first, pid}, 5_000

        second = in_transaction.(:second, false)
        # the second claim waits for the first transaction's lock on the blob
        assert Task.yield(second, 300) == nil

        send(pid, :go)
        assert {:ok, :done} = Task.await(first, 10_000)
        assert {:ok, :done} = Task.await(second, 10_000)

        assert variant_rows(source) == [{"first", :ready}, {"second", :ready}]
      after
        cleanup([source])
      end
    end

    # An attach in a transaction of the caller's claims its eager variants,
    # which locks the source blob until that transaction ends. A plain attach
    # of the same blob to the same record locks the record, then the blob in
    # its link step. The first takes the record's lock before its claims, so
    # it waits instead of holding the blob while it waits for the record.
    # The changeset is built in the caller's transaction, or outside it and
    # run in it; the second takes the steps of an attach outside one
    for {built, inside?} <- [{"built in it", true}, {"built outside it", false}] do
      test "an attach in a caller's transaction (#{built}) and a plain attach of one blob to one record both commit" do
        inside? = unquote(inside?)
        source = unboxed(fn -> source!() end)
        test = self()

        try do
          post = unboxed(fn -> Ash.create!(PgPost, %{title: "claims"}) end)

          # the plain attach, held once it holds the lock on the post
          plain =
            Task.async(fn ->
              unboxed(fn ->
                post
                |> Ash.Changeset.for_update(:update_report_blob, %{
                  report_blob_id: AshStorage.Test.Helpers.signed_id(source, PgPost, :report)
                })
                |> Ash.Changeset.before_action(fn changeset ->
                  send(test, {:holding, self()})

                  receive do
                    :go -> changeset
                  end
                end)
                |> Ash.update()
              end)
            end)

          assert_receive {:holding, pid}, 5_000

          build = fn ->
            Ash.Changeset.for_update(post, :update_fragile_blob, %{
              fragile_blob_id: AshStorage.Test.Helpers.signed_id(source, PgPost, :fragile)
            })
          end

          nested =
            Task.async(fn ->
              unboxed(fn ->
                changeset = if inside?, do: nil, else: build.()

                Ash.transact(PgPost, fn ->
                  Ash.update!(changeset || build.())
                end)
              end)
            end)

          # it waits for the post, before it claims anything
          assert Task.yield(nested, 300) == nil
          assert eager_rows(source) == [{"eager_upper", :ready}]

          send(pid, :go)
          assert {:ok, _} = Task.await(plain, 10_000)
          assert {:ok, _} = Task.await(nested, 10_000)

          assert eager_rows(source) ==
                   [{"checked", :ready}, {"eager_upper", :ready}, {"upper", :ready}]
        after
          cleanup([source])
        end
      end
    end

    defp in_task(fun), do: Task.async(fn -> unboxed(fun) end)

    # A generation on a connection of its own that stops in its transform
    # until the test sends `:go`
    defp held_unboxed(source, name) do
      test = self()

      task =
        in_task(fn ->
          Process.put(:hold_for, test)
          generate(source, name)
        end)

      assert_receive {:transforming, ^name, pid}, 5_000
      {task, pid}
    end

    test "of several calls for one variant, one generates it and the others get nothing" do
      source = unboxed(fn -> source!() end)

      try do
        {first, pid} = held_unboxed(source, :thumb)

        others = for _ <- 1..6, do: in_task(fn -> generate(source, :thumb) end)
        assert Enum.all?(Task.await_many(others, 10_000), &(&1 == {:error, :not_claimable}))

        send(pid, :go)
        assert {:ok, ready} = Task.await(first, 10_000)

        assert variant_rows(source) == [{"thumb", :ready}]
        assert Enum.sort(Store.list_keys()) == Enum.sort([source.key, ready.key])
      after
        cleanup([source])
      end
    end

    test "past the variant_timeout, another call takes the claim over and the late claimant ends with nothing" do
      source = unboxed(fn -> source!() end)

      try do
        {late, pid} = held_unboxed(source, :thumb)
        first = unboxed(fn -> source |> row(:thumb) |> age!(16) end)

        assert {:ok, taken} = unboxed(fn -> generate(source, :thumb) end)
        refute taken.key == first.key

        send(pid, :go)
        assert {:error, :claim_lost} = Task.await(late, 10_000)

        assert variant_rows(source) == [{"thumb", :ready}]
        assert Enum.sort(Store.list_keys()) == Enum.sort([source.key, taken.key])
      after
        cleanup([source])
      end
    end

    test "a purge of the source while its variant is generated leaves no row and no file" do
      {post, source} =
        unboxed(fn ->
          post = Ash.create!(PgPost, %{title: "claims"})
          {:ok, %{blob: blob}} = Operations.attach(post, :documents, "hello", filename: "c.txt")
          {post, blob}
        end)

      try do
        {task, pid} = held_unboxed(source, :thumb)
        claimed = unboxed(fn -> row(source, :thumb) end)

        assert {:ok, [_]} = unboxed(fn -> Operations.purge(post, :documents, all: true) end)
        # the blob resource leaves the purge to its job; this is what the job runs
        unboxed(fn -> Operations.purge_marked(PgBlob, authorize?: false) end)
        assert variant_rows(source) == []

        send(pid, :go)
        assert {:error, :claim_lost} = Task.await(task, 10_000)

        refute Store.exists?(claimed.key)
        refute Store.exists?(source.key)
        assert variant_rows(source) == []
      after
        cleanup([source])
      end
    end
  end
end
