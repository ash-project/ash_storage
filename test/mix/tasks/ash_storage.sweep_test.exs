defmodule Mix.Tasks.AshStorage.SweepTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [source: 1]

  import ExUnit.CaptureLog

  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: Store
  alias Mix.Tasks.AshStorage.Sweep

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources, host: Mix.Tasks.AshStorage.SweepTest.Post
  end

  defmodule Tenanted do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: Mix.Tasks.AshStorage.SweepTest.Post,
      attachment: false,
      multitenancy: :context
  end

  defmodule Post do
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
      blob_resource(Mix.Tasks.AshStorage.SweepTest.Storage.Blob)
      attachment_resource(Mix.Tasks.AshStorage.SweepTest.Storage.Attachment)

      has_one_attached(:cover)
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  @blob Storage.Blob
  @name inspect(Storage.Blob)

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  # A blob with its file and no attachment row, past the grace period
  defp aged!(attrs \\ %{}) do
    key = AshStorage.generate_key()
    {:ok, _} = Store.upload(key, source("x"), Context.new([]))
    past = DateTime.add(DateTime.utc_now(), -3, :day)

    Ash.Seed.seed!(
      @blob,
      Map.merge(
        %{
          key: key,
          filename: "x.txt",
          service_name: "test",
          state: :stored,
          inserted_at: past,
          updated_at: past
        },
        attrs
      )
    )
  end

  defp reread(blob), do: Ash.get(@blob, blob.id, action: :read_blobs, authorize?: false)

  defp output do
    receive do
      {:mix_shell, :info, [text]} -> text
    after
      0 -> flunk("nothing printed")
    end
  end

  test "sweeps and prints the counts" do
    blob = aged!()

    Sweep.run([@name])

    assert output() == """
           #{@name}:
             marked for purge: 0
             unattached past the grace period: 1
             marked by this run: 1
             purged: 1
             restored: 0
             errors: 0\
           """

    assert {:error, _} = reread(blob)
  end

  test "--dry-run counts and changes nothing" do
    blob = aged!()

    Sweep.run([@name, "--dry-run"])

    assert output() =~ "dry run:\n  marked for purge: 0\n  unattached past the grace period: 1"
    assert {:ok, %{state: :stored}} = reread(blob)
  end

  test "--limit takes that many blobs" do
    for _ <- 1..3, do: aged!()

    Sweep.run([@name, "--limit", "2"])

    assert output() =~ "purged: 2\n"
  end

  test "--tenant sweeps that tenant" do
    past = DateTime.add(DateTime.utc_now(), -3, :day)

    Ash.Seed.seed!(
      Tenanted.Blob,
      %{key: "k", filename: "x.txt", service_name: "test", updated_at: past},
      tenant: "one"
    )

    Sweep.run([inspect(Tenanted.Blob), "--tenant", "one", "--dry-run"])

    assert output() =~ "unattached past the grace period: 1"
  end

  test "an unknown module fails with a message" do
    assert_raise Mix.Error, "Could not find the module NoSuch.Blob", fn ->
      Sweep.run(["NoSuch.Blob"])
    end
  end

  test "a module that is not a blob resource fails with a message" do
    assert_raise Mix.Error, ~r/#{inspect(Post)} is not a blob resource/, fn ->
      Sweep.run([inspect(Post)])
    end
  end

  test "prints each blob that could not be purged and exits non-zero" do
    blob = aged!(%{service_name: "failing_delete"})

    capture_log(fn ->
      assert_raise Mix.Error, "1 blob(s) could not be swept; see above", fn ->
        Sweep.run([@name])
      end
    end)

    assert output() =~ "errors: 1"
    assert_received {:mix_shell, :error, ["  " <> line]}
    assert line =~ blob.id
    assert {:ok, %{state: :purging}} = reread(blob)
  end
end
