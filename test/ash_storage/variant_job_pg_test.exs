defmodule AshStorage.VariantJobPgTest do
  # `generate: :oban` variants on Postgres: one row and one job per variant,
  # written with the attachment row, and a job that runs the variant as its
  # declaration has it when the job runs
  use AshStorage.RepoCase, async: false
  use Oban.Testing, repo: AshStorage.TestRepo

  require Ash.Query

  import AshStorage.Test.Helpers, only: [drain: 2, drain: 3, plug_upload: 2, worker: 2]

  alias AshStorage.Operations
  alias AshStorage.Pipeline.Rows
  alias AshStorage.Service.Test, as: Store

  use AshStorage.Test.StorageResources,
    data_layer: :postgres,
    host: AshStorage.VariantJobPgTest.Post,
    oban: [triggers: [:generate_variant], max_attempts: 2]

  alias __MODULE__.Blob

  setup do
    AshStorage.Test.RefusingUploadService.watch_missing_deletes()
    :ok
  end

  defmodule OptsVariant do
    @moduledoc false
    # Keeps the options it was called with, as Elixir terms
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def transform(source, dest, opts) do
      File.cp!(source, dest)
      {:ok, %{opts: inspect(opts)}}
    end
  end

  defmodule ImageOnlyVariant do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(content_type), do: String.starts_with?(content_type, "image/")

    @impl true
    def transform(source, dest, _opts) do
      File.cp!(source, dest)
      {:ok, %{}}
    end
  end

  defmodule Post do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage]

    require Ash.Query

    postgres do
      table "posts"
      repo(AshStorage.TestRepo)
    end

    storage do
      # the test service, which reports deletes of keys with no file
      service(:refusing)
      blob_resource(AshStorage.VariantJobPgTest.Blob)
      attachment_resource(AshStorage.VariantJobPgTest.Attachment)

      has_one_attached :report do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :oban)
        variant(:broken, AshStorage.Test.FailingVariant, generate: :oban)
        variant(:picture, AshStorage.VariantJobPgTest.ImageOnlyVariant, generate: :oban)
      end

      has_one_attached :tuned do
        variant(
          :tuned,
          {AshStorage.VariantJobPgTest.OptsVariant, mode: :fast, sizes: [small: {1, :px}]},
          generate: :oban,
          version: 2
        )
      end

      # the same blob through another attachment, with the same `upper`
      has_one_attached :copy do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :oban)
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, create: [:title]]

      update :update_copy_blob do
        require_atomic? false
        argument :copy_blob_id, :string, allow_nil?: false
        change attach_blob(:copy, argument: :copy_blob_id)
      end

      update :update_report_blob do
        require_atomic? false
        argument :report_blob_id, :string, allow_nil?: false
        change attach_blob(:report, argument: :report_blob_id)
      end

      # Runs the variant job's scheduler and worker while the attach is
      # under way: after the file is stored, before the attachment row is
      # written
      update :attach_report_probed do
        require_atomic? false
        argument :report, :file, allow_nil?: false

        change attach_file(:report)

        change before_action(fn changeset, _context ->
                 due =
                   AshStorage.VariantJobPgTest.Blob
                   |> Ash.Query.filter(variant_due)
                   |> Ash.count!(action: :read_blobs, authorize?: false)

                 AshOban.Test.schedule_and_run_triggers(
                   {AshStorage.VariantJobPgTest.Blob, :generate_variant}
                 )

                 send(self(), {:probe, due})
                 changeset
               end)
      end
    end
  end

  defp attach!(name, content, opts \\ []) do
    post = Ash.create!(Post, %{title: "variants"})

    {:ok, %{blob: blob}} =
      Operations.attach(post, name, content,
        filename: "f.txt",
        content_type: Keyword.get(opts, :content_type, "text/plain")
      )

    {post, blob}
  end

  defp rows(blob) do
    Blob
    |> Ash.Query.filter(variant_of_blob_id == ^blob.id)
    |> Ash.read!(action: :read_blobs, authorize?: false)
    |> Map.new(&{&1.variant_name, &1})
  end

  defp statuses(blob), do: Map.new(rows(blob), fn {name, row} -> {name, row.variant_status} end)

  defp signed(blob, name) do
    {:ok, id} = Operations.sign_blob_id(blob, Post, name)
    id
  end

  test "an attach writes a pending row and a job per variant with its attachment row, so a job run before finds nothing" do
    post = Ash.create!(Post, %{title: "probed"})

    post
    |> Ash.Changeset.for_update(:attach_report_probed, %{report: plug_upload("loud", "r.txt")})
    |> Ash.update!()

    # no row was due yet, so the scheduler had nothing to start
    assert_received {:probe, 0}

    blob = Ash.load!(post, report: :blob).report.blob
    # the variant that does not accept the file gets no row
    assert statuses(blob) == %{"upper" => :pending, "broken" => :pending}

    jobs = all_enqueued(worker: worker(Blob, :generate_variant))

    assert jobs |> Enum.map(& &1.args["primary_key"]["id"]) |> Enum.sort() ==
             blob |> rows() |> Map.values() |> Enum.map(& &1.id) |> Enum.sort()

    assert %{success: 1, failure: 1} = drain(Blob, :generate_variant)

    # one variant's failure leaves the other ready
    assert %{"upper" => upper, "broken" => broken} = rows(blob)
    assert {upper.variant_status, upper.state} == {:ready, :stored}
    assert {:ok, "LOUD"} = Store.download(upper.key, [])
    assert broken.variant_status == :pending
    assert broken.ash_storage["variant"] == %{"error" => ":transform_failed"}

    # neither job deleted anything: the pending rows had no file, and the
    # failing transform wrote none
    refute_received {:missing_delete, _}
  end

  test "a variant that fails its last attempt stays :failed, and the scheduler leaves it" do
    {_post, blob} = attach!(:report, "x")

    # two attempts of the failing variant's job, the second its last
    result = drain(Blob, :generate_variant, with_scheduled: true, with_recursion: true)
    assert {result.success, result.discard} == {1, 1}

    assert %{"broken" => %{variant_status: :failed, ash_storage: state}} = rows(blob)
    assert state["variant"] == %{"error" => ":transform_failed"}

    AshOban.Test.schedule_and_run_triggers({Blob, :generate_variant})
    assert statuses(blob)["broken"] == :failed
    refute_received {:missing_delete, _}
  end

  # The uppercase transform returns a reference with "NONAME", so the
  # variant's finished row cannot be written on Postgres
  test "a variant whose finished row cannot be written is retried by the job, and :failed after the last attempt" do
    {_post, blob} = attach!(:report, "noname")

    assert %{failure: 2} = drain(Blob, :generate_variant)
    assert %{variant_status: :pending, ash_storage: state} = rows(blob)["upper"]
    assert state["variant"]["error"] =~ "Jason.Encoder"

    drain(Blob, :generate_variant, with_scheduled: true, with_recursion: true)
    assert %{variant_status: :failed, key: key} = rows(blob)["upper"]
    refute Store.exists?(key)
  end

  test "an attach that declares a failed variant asks for it again" do
    {_post, blob} = attach!(:report, "x")
    drain(Blob, :generate_variant, with_scheduled: true, with_recursion: true)
    assert statuses(blob)["broken"] == :failed

    other = Ash.create!(Post, %{title: "again"})

    other
    |> Ash.Changeset.for_update(:update_report_blob, %{report_blob_id: signed(blob, :report)})
    |> Ash.update!()

    %{"broken" => broken, "upper" => upper} = rows(blob)
    assert broken.variant_status == :pending
    refute Map.has_key?(broken.ash_storage, "variant")
    assert upper.variant_status == :ready

    # one job, for the failed variant only
    assert [job] = all_enqueued(worker: worker(Blob, :generate_variant))
    assert job.args["primary_key"]["id"] == broken.id
  end

  test "the job runs the variant with its options as declared, and gives the digest the URL looks up" do
    {post, blob} = attach!(:tuned, "same")
    assert %{success: 1} = drain(Blob, :generate_variant)

    assert %{"tuned" => tuned} = rows(blob)
    assert tuned.variant_status == :ready
    assert tuned.analysis["transform"]["opts"] == inspect(mode: :fast, sizes: [small: {1, :px}])

    keys = Store.list_keys()
    post = Ash.load!(post, :tuned_tuned_url)
    assert String.ends_with?(post.tuned_tuned_url, "/" <> tuned.key)
    assert Store.list_keys() == keys
  end

  test "a blob held by two attachments that declare the same variant has one row and one job" do
    {_post, blob} = attach!(:report, "x")
    other = Ash.create!(Post, %{title: "copy"})

    other
    |> Ash.Changeset.for_update(:update_copy_blob, %{copy_blob_id: signed(blob, :copy)})
    |> Ash.update!()

    # the row `copy` declares is the one `report` declared: nothing new
    assert Map.keys(statuses(blob)) |> Enum.sort() == ["broken", "upper"]
    assert length(all_enqueued(worker: worker(Blob, :generate_variant))) == 2

    drain(Blob, :generate_variant)
    assert statuses(blob)["upper"] == :ready
  end

  test "a row that no declaration has any more becomes :failed; one whose variant no longer accepts the file, :not_applicable" do
    {_post, blob} = attach!(:report, "x")
    drain(Blob, :generate_variant, with_scheduled: true, with_recursion: true)

    # a row of a variant since removed, and one of `picture`, written while
    # it accepted text
    {:ok, picture} = AshStorage.Pipeline.resolve(Post, :report)
    picture_def = Enum.find(picture.attachment.variants, &(&1.name == :picture))

    for {name, digest} <- [
          {"gone", "v1:0000000000000000"},
          {"picture", AshStorage.VariantDefinition.digest(picture_def)}
        ] do
      {:ok, row} =
        Rows.create_variant(
          Blob,
          %{
            key: AshStorage.generate_key(),
            filename: "#{name}.txt",
            service_name: "test",
            variant_of_blob_id: blob.id,
            variant_name: name,
            variant_digest: digest
          },
          :pending,
          []
        )

      AshOban.run_trigger(row, :generate_variant)
    end

    assert %{success: 2} = drain(Blob, :generate_variant)

    assert %{"gone" => gone, "picture" => picture} = rows(blob)
    assert gone.variant_status == :failed

    assert gone.ash_storage["variant"]["error"] ==
             "no attachment that holds the source declares this variant"

    assert picture.variant_status == :not_applicable
    refute Map.has_key?(picture.ash_storage, "variant")
  end

  test "a job whose row another call holds, or that is no longer due, does nothing" do
    {_post, blob} = attach!(:report, "x")
    %{"upper" => upper} = rows(blob)

    # a request to the variant route generates it first
    {:ok, target} = AshStorage.Pipeline.resolve(Post, :report)
    upper_def = Enum.find(target.attachment.variants, &(&1.name == :upper))

    assert {:ok, %{id: id, key: key}} =
             AshStorage.VariantGenerator.generate(
               blob,
               upper_def,
               target,
               %AshStorage.Pipeline.Scope{},
               :request
             )

    assert id == upper.id
    drain(Blob, :generate_variant)

    assert %{"upper" => %{variant_status: :ready, key: ^key}} = rows(blob)
  end

  defp variant_row!(blob, name, digest, status) do
    {:ok, row} =
      Rows.create_variant(
        Blob,
        %{
          key: AshStorage.generate_key(),
          filename: "#{name}.txt",
          service_name: "test",
          variant_of_blob_id: blob.id,
          variant_name: name,
          variant_digest: digest
        },
        status,
        []
      )

    row
  end

  test "a pending row of a variant whose options changed since becomes :failed, and the variant is not made from it" do
    {_post, blob} = attach!(:report, "x")
    drain(Blob, :generate_variant, with_scheduled: true, with_recursion: true)
    %{"upper" => upper} = rows(blob)

    stale = variant_row!(blob, "upper", "v1:0000000000000000", :pending)
    AshOban.run_trigger(stale, :generate_variant)
    assert %{success: 1} = drain(Blob, :generate_variant)

    assert %{variant_status: :failed} =
             Ash.get!(Blob, stale.id, action: :read_blobs, authorize?: false)

    assert %{variant_status: :ready, key: key} =
             Ash.get!(Blob, upper.id, action: :read_blobs, authorize?: false)

    assert key == upper.key
  end

  # The job reads its row through the trigger's `where`; the row can be
  # claimed, or made ready, between that read and the job's run
  test "a job leaves a row it cannot place that another call holds or that is ready" do
    {_post, blob} = attach!(:report, "x")

    for status <- [:processing, :ready] do
      row = variant_row!(blob, "gone_#{status}", "v1:0000000000000000", status)
      assert :ok = AshStorage.Pipeline.VariantJob.run(row, %AshStorage.Pipeline.Scope{}, true)

      assert %{variant_status: ^status} =
               Ash.get!(Blob, row.id, action: :read_blobs, authorize?: false)
    end
  end
end
