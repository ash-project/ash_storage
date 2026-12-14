defmodule AshStorage.UploadBeforeTransactionPgTest do
  # An attach uploads before the action's transaction, with the blob row
  # created first, and a failed attach removes what it uploaded
  use AshStorage.RepoCase, async: false

  import ExUnit.CaptureLog

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.Test.KnownGap

  # Fails today, with the issue that explains it; flunks once it passes
  @gaps %{rollback_leaves_object: "#109"}

  # The test service, which tells the test process, while it uploads, whether
  # a transaction is open and in what state the blob row is. It stores the
  # content "STORED" and then returns an error, and it signs no direct
  # upload.
  defmodule ProbeService do
    @moduledoc false
    use AshStorage.Test.DelegatingService

    require Ash.Query

    @impl true
    def upload(key, source, ctx) do
      blob = AshStorage.UploadBeforeTransactionPgTest.Probe.Blob

      row =
        blob
        |> Ash.Query.filter(key == ^key)
        |> Ash.read_one!(action: :read_blobs, authorize?: false)

      send(self(), {:upload, Ash.DataLayer.in_transaction?(blob), row && row.state})

      with {:ok, _} <- AshStorage.Service.Test.upload(key, source, ctx) do
        if AshStorage.Service.Source.binary(source) == "STORED",
          do: {:error, :failed_after_storing},
          else: {:ok, %{}}
      end
    end

    @impl true
    def direct_upload(_key, _ctx, _request), do: {:error, :not_signed}
  end

  # A variant that tells the test process whether a transaction is open
  defmodule ProbeVariant do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def transform(source, dest, _opts) do
      blob = AshStorage.UploadBeforeTransactionPgTest.Probe.Blob
      send(self(), {:variant, Ash.DataLayer.in_transaction?(blob)})
      File.cp!(source, dest)
      {:ok, %{}}
    end
  end

  defmodule Probe do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      services: [probe: {AshStorage.UploadBeforeTransactionPgTest.ProbeService, []}],
      host: AshStorage.UploadBeforeTransactionPgTest.ProbePost
  end

  defmodule Undeletable do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      services: [failing_delete: {AshStorage.Test.FailingDeleteService, []}],
      host: AshStorage.UploadBeforeTransactionPgTest.UndeletablePost
  end

  # A host whose service cannot delete, with an action that fails after the
  # write for a record titled "fail"
  defmodule UndeletablePost do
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
      service(:failing_delete)
      blob_resource(AshStorage.UploadBeforeTransactionPgTest.Undeletable.Blob)
      attachment_resource(AshStorage.UploadBeforeTransactionPgTest.Undeletable.Attachment)

      has_one_attached(:cover_image)
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy]

      create :create_with_cover do
        accept [:title]
        argument :cover_image, :file, allow_nil?: true

        change attach_file(:cover_image)

        change after_action(fn
                 _changeset, %{title: "fail"}, _context -> {:error, "refused"}
                 _changeset, record, _context -> {:ok, record}
               end)
      end
    end
  end

  defmodule ProbePost do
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
      service(:probe)
      blob_resource(AshStorage.UploadBeforeTransactionPgTest.Probe.Blob)
      attachment_resource(AshStorage.UploadBeforeTransactionPgTest.Probe.Attachment)

      has_one_attached(:cover_image)
      has_one_attached(:back_image)

      # the first variant is made before the second fails
      has_one_attached :fragile do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
        variant(:checked, AshStorage.Test.FailOnMarkerVariant, generate: :eager)
      end

      has_one_attached :probed do
        variant(:probe, AshStorage.UploadBeforeTransactionPgTest.ProbeVariant, generate: :eager)
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]

      update :attach_both do
        require_atomic? false
        argument :cover_image, :file, allow_nil?: true
        argument :back_image, :file, allow_nil?: true

        change attach_file(:cover_image)
        change attach_file(:back_image)
      end

      # fails after the write for a record titled "fail"
      create :create_with_cover do
        accept [:title]
        argument :cover_image, :file, allow_nil?: true

        change attach_file(:cover_image)

        change after_action(fn
                 _changeset, %{title: "fail"}, _context -> {:error, "refused"}
                 _changeset, record, _context -> {:ok, record}
               end)
      end
    end
  end

  alias __MODULE__.{Probe, ProbePost, Undeletable, UndeletablePost}

  defp post!, do: Ash.create!(ProbePost, %{title: "probe"})

  defp attach(post, name, content),
    do: Operations.attach(post, name, content, filename: "f.txt", content_type: "text/plain")

  defp blobs, do: Ash.read!(Probe.Blob, action: :read_blobs, authorize?: false)

  test "the service uploads with no transaction open, under a :pending row" do
    assert {:ok, _} = attach(post!(), :cover_image, "x")
    assert_received {:upload, false, :pending}
  end

  test "an eager variant is generated with no transaction open" do
    assert {:ok, _} = attach(post!(), :probed, "x")
    assert_received {:variant, false}
  end

  test "inside the caller's transaction the service uploads inside it" do
    post = post!()
    assert {:ok, {:ok, _}} = TestRepo.transaction(fn -> attach(post, :cover_image, "x") end)
    assert_received {:upload, true, :pending}
  end

  # Its transaction hooks run inside the caller's transaction, and Ash warns
  test "built outside the caller's transaction and run inside it, an attach keeps its file" do
    changeset =
      Ash.Changeset.for_update(post!(), :attach_cover_image, %{io: "x", filename: "f.txt"})

    capture_log(fn ->
      assert {:ok, {:ok, _}} = TestRepo.transaction(fn -> Ash.update(changeset) end)
    end)

    assert [blob] = blobs()
    assert blob.state == :stored
    assert Store.list_keys() == [blob.key]
  end

  # The upload is refused after the row was written: the file goes, and the
  # caller's transaction decides about the row
  test "built outside the caller's transaction and run inside it, an attach refused after its upload deletes the file" do
    changeset =
      Ash.Changeset.for_update(post!(), :attach_cover_image, %{io: "STORED", filename: "f.txt"})

    capture_log(fn ->
      assert {:ok, {:error, _}} = TestRepo.transaction(fn -> Ash.update(changeset) end)
    end)

    assert [%{state: :pending}] = blobs()
    assert Store.list_keys() == []
  end

  test "a service that stores the file and then fails leaves no blob and no file" do
    assert {:error, _} = attach(post!(), :cover_image, "STORED")

    assert blobs() == []
    assert Store.list_keys() == []
  end

  test "a failed attach whose file cannot be deleted leaves its blob marked, for a later purge" do
    upload = AshStorage.Test.Helpers.plug_upload("x", "x.txt")

    log =
      capture_log(fn ->
        assert {:error, error} =
                 UndeletablePost
                 |> Ash.Changeset.for_create(:create_with_cover, %{
                   title: "fail",
                   cover_image: upload
                 })
                 |> Ash.create()

        assert Exception.message(error) =~ "refused"
      end)

    assert log =~ "could not purge"
    assert [blob] = Ash.read!(Undeletable.Blob, action: :read_blobs, authorize?: false)
    assert blob.state == :purging
    assert Store.list_keys() == [blob.key]

    # once the service deletes again, a later purge removes it
    Ash.Seed.update!(blob, %{service_name: "test"})

    capture_log(fn ->
      assert {:ok, %{purged: 1}} = Operations.purge_marked(Undeletable.Blob)
    end)

    assert Store.list_keys() == []
  end

  test "a stream bulk create in which one record fails leaves no blob and no file" do
    inputs =
      for title <- ["kept", "fail"] do
        %{title: title, cover_image: AshStorage.Test.Helpers.plug_upload(title, "#{title}.txt")}
      end

    result =
      Ash.bulk_create(inputs, ProbePost, :create_with_cover,
        strategy: :stream,
        return_errors?: true,
        return_records?: true
      )

    assert result.status == :error
    assert Ash.read!(ProbePost) == []
    assert blobs() == []
    assert Store.list_keys() == []
  end

  test "nested, an attach that fails in its own hooks deletes the files it uploaded" do
    post = post!()

    assert {:error, _} = TestRepo.transaction(fn -> attach(post, :fragile, "FAIL") end)

    assert blobs() == []
    assert Store.list_keys() == []
  end

  test "nested, two attaches whose link fails delete both files" do
    post = post!()

    mark_blobs = fn changeset ->
      for blob <- blobs(), do: Ash.Seed.update!(blob, %{state: :purging})
      changeset
    end

    assert {:error, _} =
             TestRepo.transaction(fn ->
               post
               |> Ash.Changeset.for_update(:attach_both, %{
                 cover_image: AshStorage.Test.Helpers.plug_upload("a", "a.txt"),
                 back_image: AshStorage.Test.Helpers.plug_upload("b", "b.txt")
               })
               |> Ash.Changeset.before_action(mark_blobs)
               |> Ash.update()
             end)

    assert blobs() == []
    assert Store.list_keys() == []
  end

  test "nested, the caller's rollback leaves no file" do
    post = post!()

    TestRepo.transaction(fn ->
      {:ok, _} = attach(post, :cover_image, "x")
      TestRepo.rollback(:undo)
    end)

    assert blobs() == []

    KnownGap.check(@gaps, :rollback_leaves_object, fn ->
      assert Store.list_keys() == []
    end)
  end

  test "prepare_direct_upload/3 writes no blob row when the service refuses" do
    assert {:error, :not_signed} =
             Operations.prepare_direct_upload(ProbePost, :cover_image,
               filename: "d.txt",
               byte_size: 5
             )

    assert blobs() == []
  end
end
