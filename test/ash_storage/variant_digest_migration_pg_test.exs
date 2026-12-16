defmodule AshStorage.VariantDigestMigrationPgTest do
  # The digest rewrite of the "Migrating to 1.0" guide, compiled from the
  # guide itself and run against variant rows that carry the old digest
  use AshStorage.RepoCase, async: false

  require Ash.Query

  alias AshStorage.Pipeline.Scope
  alias AshStorage.Service.Test, as: Store
  alias AshStorage.VariantDefinition

  @guide Path.expand("../../documentation/topics/migrating-to-1.0.md", __DIR__)
  @external_resource @guide

  # the block is indented under a list item
  [[indent, snippet]] =
    Regex.scan(
      ~r/^( *)```elixir\n((?:\1)defmodule MyApp\.Release\.VariantDigests .*?)^\1```/ms,
      File.read!(@guide),
      capture: :all_but_first
    )

  snippet
  |> String.split("\n")
  |> Enum.map_join("\n", &String.replace_prefix(&1, indent, ""))
  |> String.replace("MyApp.Release.VariantDigests", "#{inspect(__MODULE__)}.VariantDigests")
  |> Code.compile_string()

  alias __MODULE__.VariantDigests

  defmodule LowercaseVariant do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_), do: true

    @impl true
    def transform(source_path, dest_path, opts) do
      File.write!(dest_path, String.downcase(File.read!(source_path)) <> opts[:suffix])
      {:ok, %{content_type: "text/plain"}}
    end
  end

  defmodule Blob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage.BlobResource]

    postgres do
      table "storage_blobs"
      repo(AshStorage.TestRepo)
    end

    services do
      service :test, {AshStorage.Service.Test, []}
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule Attachment do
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
      blob_resource(AshStorage.VariantDigestMigrationPgTest.Blob)
      belongs_to_resource(:post, AshStorage.VariantDigestMigrationPgTest.Post)
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule Post do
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
      blob_resource(AshStorage.VariantDigestMigrationPgTest.Blob)
      attachment_resource(AshStorage.VariantDigestMigrationPgTest.Attachment)

      has_one_attached :cover do
        variant(:thumb, {AshStorage.Test.UppercaseVariant, suffix: "!"}, generate: :eager)
        variant(:plain, AshStorage.Test.UppercaseVariant, generate: :eager)
      end

      # the same name and options as `cover`'s `thumb`, another module
      has_one_attached :photo do
        variant(:thumb, {AshStorage.VariantDigestMigrationPgTest.LowercaseVariant, suffix: "!"},
          generate: :eager
        )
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

  defp variant(attachment, name) do
    {:ok, attachment} = AshStorage.Info.attachment(Post, attachment)
    Enum.find(attachment.variants, &(&1.name == name))
  end

  # The digest a row written before 1.0 carries
  defp old_digest(variant) do
    {module, options} = VariantDefinition.normalize(variant)

    :crypto.hash(:sha256, :erlang.term_to_binary({module, options}))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  # A variant row with its file, as it was before the upgrade: generated now,
  # and given `digest`
  defp old_row(source, variant, digest) do
    {:ok, target} = AshStorage.Pipeline.resolve(Post, :cover)
    {:ok, row} = AshStorage.VariantGenerator.generate(source, variant, target, %Scope{}, :request)

    row
    |> Ash.Changeset.for_update(:update_blob)
    |> Ash.Changeset.force_change_attribute(:variant_digest, digest)
    |> Ash.update!(authorize?: false)
  end

  defp rows(source) do
    Blob
    |> Ash.Query.filter(variant_of_blob_id == ^source.id)
    |> Ash.read!(action: :read_blobs, authorize?: false)
  end

  test "the guide's module gives the variant rows their new digests" do
    post = Ash.create!(Post, %{title: "digests"})

    {:ok, %{blob: source}} =
      AshStorage.Operations.attach(post, :cover, "Hello",
        filename: "a.txt",
        content_type: "text/plain"
      )

    thumb = variant(:cover, :thumb)
    lower_thumb = variant(:photo, :thumb)
    plain = variant(:cover, :plain)

    # two rows that the new digest makes one
    upper = old_row(source, thumb, old_digest(thumb))
    lower = old_row(source, lower_thumb, old_digest(lower_thumb))
    refute old_digest(thumb) == old_digest(lower_thumb)
    assert VariantDefinition.digest(thumb) == VariantDefinition.digest(lower_thumb)

    plain_row = old_row(source, plain, old_digest(plain))

    # a variant no host declares
    gone =
      old_row(
        source,
        %VariantDefinition{name: :gone, module: AshStorage.Test.UppercaseVariant},
        "0123456789abcdef"
      )

    assert {:ok, %{purged: 1}} = VariantDigests.run(Blob, [Post])

    after_run = Map.new(rows(source), &{&1.id, &1})
    assert map_size(after_run) == 3

    assert after_run[plain_row.id].variant_digest == VariantDefinition.digest(plain)
    assert after_run[gone.id].variant_digest == "0123456789abcdef"

    # one of the two is kept under the new digest, the other is purged with
    # its file
    [kept] = Enum.filter([upper, lower], &Map.has_key?(after_run, &1.id))
    [purged] = [upper, lower] -- [kept]
    assert after_run[kept.id].variant_digest == VariantDefinition.digest(thumb)
    assert Store.exists?(kept.key)
    refute Store.exists?(purged.key)

    # the URL finds the rewritten rows and generates nothing
    keys = Store.list_keys()

    post = Ash.load!(post, [:cover_thumb_url, :cover_plain_url])
    assert String.ends_with?(post.cover_thumb_url, "/" <> kept.key)
    assert String.ends_with?(post.cover_plain_url, "/" <> plain_row.key)
    assert Store.list_keys() == keys

    # a second run finds nothing to do
    assert {:ok, %{purged: 0}} = VariantDigests.run(Blob, [Post])

    assert Map.new(rows(source), &{&1.id, &1.variant_digest}) ==
             Map.new(after_run, fn {id, row} -> {id, row.variant_digest} end)
  end
end
