defmodule Mix.Tasks.AshStorage.Variants.PruneTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [source: 1]

  import ExUnit.CaptureLog

  alias AshStorage.Operations
  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: Store
  alias Mix.Tasks.AshStorage.Variants.Prune

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources, host: Mix.Tasks.AshStorage.Variants.PruneTest.Post
  end

  defmodule Tenanted do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: Mix.Tasks.AshStorage.Variants.PruneTest.TenantPost,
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
      attachment_resource(Mix.Tasks.AshStorage.Variants.PruneTest.Storage.Attachment)

      has_one_attached :cover do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  defmodule TenantPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    multitenancy do
      strategy :context
    end

    storage do
      service(:test)
      attachment_resource(Mix.Tasks.AshStorage.Variants.PruneTest.Tenanted.Attachment)

      has_one_attached :cover do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  @name inspect(Storage.Blob)

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  # A variant of an attached source that no declaration produces
  defp stale!(attrs \\ %{}, host \\ Post, opts \\ []) do
    {:ok, %{blob: source}} =
      host
      |> Ash.create!(%{}, opts)
      |> Operations.attach(
        :cover,
        "x",
        [filename: "x.txt", content_type: "text/plain"] ++ opts
      )

    key = AshStorage.generate_key()
    {:ok, _} = Store.upload(key, source("v"), Context.new([]))

    Ash.Seed.seed!(
      source.__struct__,
      Map.merge(
        %{
          key: key,
          filename: "v.txt",
          service_name: "test",
          state: :stored,
          variant_of_blob_id: source.id,
          variant_name: "upper",
          variant_digest: "v1:older",
          variant_status: :ready
        },
        attrs
      ),
      opts
    )
  end

  defp reread(blob, opts \\ []),
    do: Ash.get(blob.__struct__, blob.id, [action: :read_blobs, authorize?: false] ++ opts)

  defp output do
    receive do
      {:mix_shell, :info, [text]} -> text
    after
      0 -> flunk("nothing printed")
    end
  end

  test "prunes and prints the counts" do
    variant = stale!()

    Prune.run([@name])

    assert output() == """
           #{@name}:
             stale variants: 1
             purged: 1
             restored: 0
             errors: 0\
           """

    assert {:error, _} = reread(variant)
  end

  test "--dry-run counts and changes nothing" do
    variant = stale!()

    Prune.run([@name, "--dry-run"])

    assert output() == "#{@name}, dry run:\n  stale variants: 1"
    assert {:ok, %{state: :stored}} = reread(variant)
  end

  test "--limit takes that many variants" do
    for _ <- 1..3, do: stale!()

    Prune.run([@name, "--limit", "2"])

    assert output() =~ "purged: 2\n"
  end

  test "--tenant prunes that tenant" do
    pruned = stale!(%{}, TenantPost, tenant: "one")
    kept = stale!(%{}, TenantPost, tenant: "two")

    Prune.run([inspect(Tenanted.Blob), "--tenant", "one"])

    assert output() =~ "stale variants: 1\n  purged: 1\n"
    assert {:error, _} = reread(pruned, tenant: "one")
    assert {:ok, %{state: :stored}} = reread(kept, tenant: "two")
  end

  test "an unknown module fails with a message" do
    assert_raise Mix.Error, "Could not find the module NoSuch.Blob", fn ->
      Prune.run(["NoSuch.Blob"])
    end
  end

  test "a module that is not a blob resource fails with a message" do
    assert_raise Mix.Error, ~r/#{inspect(Post)} is not a blob resource/, fn ->
      Prune.run([inspect(Post)])
    end
  end

  test "prints each variant that could not be purged and exits non-zero" do
    variant = stale!(%{service_name: "failing_delete"})

    capture_log(fn ->
      assert_raise Mix.Error, "1 variant(s) could not be pruned; see above", fn ->
        Prune.run([@name])
      end
    end)

    assert output() =~ "errors: 1"
    assert_received {:mix_shell, :error, ["  " <> line]}
    assert line =~ variant.id
    assert {:ok, %{state: :purging}} = reread(variant)
  end
end
