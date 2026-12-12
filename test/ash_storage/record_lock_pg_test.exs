defmodule AshStorage.RecordLockPgTest do
  # An attach inside a caller's transaction takes the lock on the record's
  # row before its eager variants, for a `has_many_attached` too: a claim
  # keeps the source blob locked until that transaction ends, and a plain
  # attach of the same blob to the same record, which holds the record's
  # row, takes the blob's lock in its link step. On real connections,
  # outside the sandbox; the rows are deleted afterwards.
  use AshStorage.RepoCase, async: false

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store
  alias Ecto.Adapters.SQL.Sandbox

  use AshStorage.Test.StorageResources,
    data_layer: :postgres,
    host: AshStorage.RecordLockPgTest.Host

  alias __MODULE__.{Blob, Host}

  defmodule Host do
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
      service({AshStorage.Service.Test, []})
      blob_resource(AshStorage.RecordLockPgTest.Blob)
      attachment_resource(AshStorage.RecordLockPgTest.Attachment)

      has_many_attached(:files)

      # a variant with a different name on each, so that an attach through
      # one does not make the other's
      has_many_attached :gallery do
        variant(:gallery_upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end

      has_many_attached :album do
        variant(:album_upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end

      has_one_attached :cover do
        variant(:cover_upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, create: [:title]]

      # each writes the record's row, with its title, and attaches a blob
      for name <- [:gallery, :album, :cover] do
        update :"retitle_#{name}" do
          require_atomic? false
          accept [:title]
          argument :blob_id, :string, allow_nil?: false
          change attach_blob(name, argument: :blob_id)
        end
      end
    end
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(TestRepo, fun)

  defp retitle(post, name, title, source) do
    Ash.Changeset.for_update(post, :"retitle_#{name}", %{
      title: title,
      blob_id: AshStorage.Test.Helpers.signed_id(source, Host, name)
    })
  end

  defp variant_rows(source) do
    unboxed(fn ->
      Blob
      |> Ash.Query.filter(variant_of_blob_id == ^source.id)
      |> Ash.read!(action: :read_blobs, authorize?: false)
      |> Enum.map(&{&1.variant_name, &1.variant_status})
      |> Enum.sort()
    end)
  end

  defp cleanup(source) do
    unboxed(fn ->
      id = Ecto.UUID.dump!(source.id)
      TestRepo.query!("DELETE FROM storage_attachments WHERE blob_id = $1", [id])
      AshStorage.Test.Helpers.delete_variant_rows!(TestRepo, source.id)
      TestRepo.query!("DELETE FROM storage_blobs WHERE id = $1", [id])
      TestRepo.query!("DELETE FROM posts WHERE title LIKE 'lock%'")
    end)

    Store.reset!()
  end

  for plain <- [:album, :cover] do
    test "a has_many attach in a caller's transaction and a plain #{plain} attach that writes the record both commit" do
      plain = unquote(plain)
      test = self()

      {post, source} =
        unboxed(fn ->
          holder = Ash.create!(Host, %{title: "lock source"})

          {:ok, %{blob: source}} =
            Operations.attach(holder, :files, "shared",
              filename: "s.txt",
              content_type: "text/plain"
            )

          {Ash.create!(Host, %{title: "lock"}), source}
        end)

      try do
        # the plain attach, held once it has written the record's row
        plain_task =
          Task.async(fn ->
            unboxed(fn ->
              post
              |> retitle(plain, "lock plain", source)
              |> Ash.Changeset.after_action(
                fn _changeset, record ->
                  send(test, {:holding, self()})

                  receive do
                    :go -> {:ok, record}
                  end
                end,
                prepend?: true
              )
              |> Ash.update()
            end)
          end)

        assert_receive {:holding, pid}, 5_000

        nested =
          Task.async(fn ->
            unboxed(fn ->
              Ash.transact(Host, fn ->
                post |> retitle(:gallery, "lock nested", source) |> Ash.update!()
              end)
            end)
          end)

        # it waits for the record, before it claims its variant
        assert Task.yield(nested, 300) == nil
        refute {"gallery_upper", :processing} in variant_rows(source)

        send(pid, :go)
        assert {:ok, _} = Task.await(plain_task, 10_000)
        assert {:ok, _} = Task.await(nested, 10_000)

        assert {"gallery_upper", :ready} in variant_rows(source)
      after
        cleanup(source)
      end
    end
  end
end
