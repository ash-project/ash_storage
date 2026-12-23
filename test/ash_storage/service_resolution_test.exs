defmodule AshStorage.ServiceResolutionTest do
  # Every operation on an existing blob uses the service its row names, not
  # the one its host names now
  use AshStorage.StorageCase, async: false

  import ExUnit.CaptureLog
  import AshStorage.Test.Helpers, only: [prepared_blob!: 2, signed_id: 3, source: 1, read: 3]

  alias AshStorage.Error.UnknownService
  alias AshStorage.Operations
  alias AshStorage.Service.{Context, Disk}
  alias AshStorage.Service.Test, as: Store

  @root Path.join(System.tmp_dir!(), "ash_storage_service_resolution")

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.ServiceResolutionTest.Post,
      services: [
        old:
          {AshStorage.Service.Disk,
           root: Path.join(System.tmp_dir!(), "ash_storage_service_resolution"), base_url: "/old"},
        current: {AshStorage.Service.Test, []}
      ]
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
      # the name the host gives now; the blobs of these tests were stored
      # while it gave `:old`
      service(:current)
      blob_resource(AshStorage.ServiceResolutionTest.Storage.Blob)
      attachment_resource(AshStorage.ServiceResolutionTest.Storage.Attachment)

      has_one_attached :avatar do
        analyzer(AshStorage.Test.TestAnalyzer)
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end

      has_many_attached :photos do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]

      update :set_avatar_blob do
        require_atomic? false
        argument :avatar_blob_id, :string, allow_nil?: true

        change attach_blob(:avatar, argument: :avatar_blob_id)
      end
    end
  end

  @blob Storage.Blob

  setup do
    File.rm_rf!(@root)
    on_exit(fn -> File.rm_rf!(@root) end)
  end

  defp old_ctx, do: Context.new(root: @root, base_url: "/old")
  defp in_old?(key), do: File.exists?(Path.join(@root, key))

  defp reread(blob), do: Ash.get!(@blob, blob.id, action: :read_blobs, authorize?: false)

  # A post whose avatar was stored while the host named `:old`: its file is
  # in the old service, and its row names it. It has no variant yet.
  defp post_with_old_avatar(content \\ "old avatar") do
    post = Ash.create!(Post, %{})

    {:ok, %{blob: blob, record: post}} =
      Operations.attach(post, :avatar, content, filename: "a.txt", content_type: "text/plain")

    for variant <- Ash.load!(blob, :all_variants, authorize?: false).all_variants,
        do: Ash.destroy!(variant, action: :destroy_blob, authorize?: false)

    {:ok, data} = read(Store, blob.key, Context.new([]))
    :ok = Store.delete(blob.key, Context.new([]))
    {:ok, _} = Disk.upload(blob.key, source(data), old_ctx())

    {post, Ash.Seed.update!(blob, %{service_name: "old"})}
  end

  describe "a blob stored under the name the host gave before" do
    test "has its URL from the service its row names" do
      {post, _blob} = post_with_old_avatar()

      assert "/old/" <> _ = Ash.load!(post, :avatar_url).avatar_url
    end

    test "gets a variant in that service, whose row names it, and its URL from there" do
      {post, blob} = post_with_old_avatar()

      assert {:ok, _} = Operations.ensure_variant(post, :avatar, :upper)
      assert "/old/" <> _ = Ash.load!(post, :avatar_upper_url).avatar_upper_url

      [variant] = Ash.load!(reread(blob), :variants, authorize?: false).variants
      assert variant.service_name == "old"
      assert in_old?(variant.key)
      refute Store.exists?(variant.key)
      assert {:ok, "OLD AVATAR"} = read(Disk, variant.key, old_ctx())
    end

    test "is downloaded and streamed from that service" do
      {_post, blob} = post_with_old_avatar()

      assert {:ok, "old avatar"} = Operations.download(blob)
      assert {:ok, stream} = Operations.stream_download(blob)
      assert Enum.join(stream) == "old avatar"

      # an error names it
      File.rm!(Path.join(@root, blob.key))

      assert {:error, %AshStorage.Error.NotFound{service: :old, operation: :stream}} =
               Operations.download(blob)
    end

    test "gets the pending rows of its variants named for that service" do
      {post, blob} = post_with_old_avatar()
      {:ok, target} = AshStorage.Pipeline.resolve(Post, :avatar)
      scope = AshStorage.Pipeline.Scope.from_opts([])

      assert {:ok, [pending]} =
               AshStorage.VariantGenerator.pend(blob, target.attachment.variants, target, scope)

      assert pending.variant_status == :pending
      assert pending.service_name == "old"

      # and generated there
      assert {:ok, _} = Operations.ensure_variant(post, :avatar, :upper)
      assert "/old/" <> _ = Ash.load!(post, :avatar_upper_url).avatar_upper_url
      assert in_old?(reread(pending).key)
    end

    test "loses the file of a variant whose claim was taken over, in that service" do
      {post, blob} = post_with_old_avatar()
      assert {:ok, _} = Operations.ensure_variant(post, :avatar, :upper)
      [variant] = Ash.load!(reread(blob), :variants, authorize?: false).variants
      assert in_old?(variant.key)

      # a claimant that uploaded its file and stopped before it finished
      Ash.Seed.update!(variant, %{
        variant_status: :processing,
        state: :pending,
        ash_storage: %{"v" => 1, "variant" => %{"claim" => "stopped"}},
        updated_at: DateTime.add(DateTime.utc_now(), -20, :minute)
      })

      assert {:ok, _} = Operations.ensure_variant(post, :avatar, :upper)
      refute in_old?(variant.key)
      [taken_over] = Ash.load!(reread(blob), :variants, authorize?: false).variants
      assert taken_over.key != variant.key
      assert in_old?(taken_over.key)
    end

    test "is purged from that service" do
      {post, blob} = post_with_old_avatar()

      assert {:ok, _} = Operations.purge(post, :avatar)
      refute in_old?(blob.key)
    end

    test "prepared for a direct upload is confirmed against that service" do
      {:ok, upload} =
        Operations.prepare_direct_upload(Post, :avatar,
          filename: "a.txt",
          content_type: "text/plain",
          byte_size: 3
        )

      blob = upload |> prepared_blob!(@blob) |> Ash.Seed.update!(%{service_name: "old"})
      {:ok, _} = Disk.upload(blob.key, source("abc"), old_ctx())

      post =
        Post
        |> Ash.create!(%{})
        |> Ash.Changeset.for_update(:set_avatar_blob, %{
          avatar_blob_id: signed_id(blob, Post, :avatar)
        })
        |> Ash.update!()

      assert Ash.load!(post, avatar: :blob).avatar.blob.id == blob.id
      assert reread(blob).state == :stored
    end

    test "prepared for a direct upload is analyzed from that service" do
      {:ok, upload} =
        Operations.prepare_direct_upload(Post, :avatar,
          filename: "a.txt",
          content_type: "text/plain",
          byte_size: 7
        )

      blob = upload |> prepared_blob!(@blob) |> Ash.Seed.update!(%{service_name: "old"})
      {:ok, _} = Disk.upload(blob.key, source("one\ntwo"), old_ctx())

      Post
      |> Ash.create!(%{})
      |> Ash.Changeset.for_update(:set_avatar_blob, %{
        avatar_blob_id: signed_id(blob, Post, :avatar)
      })
      |> Ash.update!()

      blob = reread(blob)
      assert blob.ash_storage["analyzers"]["test_analyzer"]["status"] == "complete"
      assert blob.analysis["test_analyzer"]["line_count"] == 2
    end
  end

  describe "a row whose name the blob resource does not declare" do
    setup do
      name = "never_declared_#{System.unique_integer([:positive])}"
      {post, blob} = post_with_old_avatar()
      on_exit(fn -> assert_raise ArgumentError, fn -> String.to_existing_atom(name) end end)
      %{name: name, post: post, blob: Ash.Seed.update!(blob, %{service_name: name})}
    end

    defp unknown?(%UnknownService{name: name, reason: :not_declared}, name), do: true
    defp unknown?(error, name), do: Exception.message(error) =~ inspect(name)

    test "fails a download and a stream", %{blob: blob, name: name} do
      assert {:error, %UnknownService{name: ^name, reason: :not_declared}} =
               Operations.download(blob)

      assert {:error, %UnknownService{name: ^name}} = Operations.stream_download(blob)
    end

    test "fails the URL and a variant's URL", %{post: post, name: name} do
      assert {:error, error} = Ash.load(post, :avatar_url)
      assert unknown?(error, name)

      assert {:error, error} = Ash.load(post, :avatar_upper_url)
      assert unknown?(error, name)
    end

    test "fails the variants' URLs of a has_many attachment", %{post: post, name: name} do
      {:ok, %{blob: photo}} =
        Operations.attach(post, :photos, "photo", filename: "p.txt", content_type: "text/plain")

      Ash.Seed.update!(photo, %{service_name: name})

      assert {:error, error} = Ash.load(post, :photos_upper_urls)
      assert unknown?(error, name)
    end

    test "fails the confirmation of a direct upload", %{name: name} do
      {:ok, upload} =
        Operations.prepare_direct_upload(Post, :avatar,
          filename: "a.txt",
          content_type: "text/plain",
          byte_size: 3
        )

      blob = upload |> prepared_blob!(@blob) |> Ash.Seed.update!(%{service_name: name})

      assert {:error, error} =
               Post
               |> Ash.create!(%{})
               |> Ash.Changeset.for_update(:set_avatar_blob, %{
                 avatar_blob_id: signed_id(blob, Post, :avatar)
               })
               |> Ash.update()

      assert unknown?(error, name)
    end

    test "fails the purge of the blob, which keeps the row and the file",
         %{post: post, blob: blob, name: name} do
      log =
        capture_log(fn ->
          # the attachment goes; the blob's purge runs after it, and fails
          assert {:ok, _} = Operations.purge(post, :avatar)
        end)

      assert log =~ "could not purge the blob"
      assert log =~ inspect(name)
      assert reread(blob).state == :purging
      assert in_old?(blob.key)
    end

    test "is an error for that row alone in purge_marked/2", %{post: post, blob: blob, name: name} do
      {:ok, _} = Operations.detach(post, :avatar)
      Ash.Seed.update!(reread(blob), %{state: :purging})

      {other_post, other} = post_with_old_avatar("other")
      {:ok, _} = Operations.detach(other_post, :avatar)
      Ash.Seed.update!(reread(other), %{state: :purging})

      log =
        capture_log(fn ->
          assert {:ok, %{purged: 1, errors: [{id, error}]}} = Operations.purge_marked(@blob)
          assert id == blob.id
          assert unknown?(error, name)
        end)

      assert log =~ inspect(name)
      assert reread(blob).state == :purging
      assert in_old?(blob.key)
      refute in_old?(other.key)
    end

    test "is an error for that row alone in sweep/2", %{post: post, blob: blob, name: name} do
      {:ok, _} = Operations.detach(post, :avatar)
      past = DateTime.add(DateTime.utc_now(), -3, :day)
      Ash.Seed.update!(reread(blob), %{inserted_at: past, updated_at: past})

      capture_log(fn ->
        assert {:ok, %{marked: 1, purged: 0, errors: [{id, error}]}} = Operations.sweep(@blob)
        assert id == blob.id
        assert unknown?(error, name)
      end)

      assert reread(blob).state == :purging
      assert in_old?(blob.key)
    end
  end
end
