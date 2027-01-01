defmodule AshStorage.AttachmentHostsTest do
  # The `host` entries of a polymorphic attachment resource: which lists
  # compile, which hosts compile against them, and rows written with the
  # record type a host had before 1.0.
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.CompileError
  import AshStorage.Test.Helpers, only: [source: 1]

  require Ash.Query

  alias AshStorage.Operations

  # A polymorphic attachment resource, and one with `belongs_to_resource`,
  # that list none of the hosts compiled in the tests
  defmodule Polymorphic do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [{"post", AshStorage.Test.Post}]
  end

  defmodule Keyed do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      host: AshStorage.Test.Post
  end

  # A host listed with the value rows had before 1.0, the module name
  defmodule Legacy do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [
        {"Elixir.AshStorage.AttachmentHostsTest.LegacyPost",
         AshStorage.AttachmentHostsTest.LegacyPost}
      ]
  end

  defmodule LegacyPost do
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
      attachment_resource(AshStorage.AttachmentHostsTest.Legacy.Attachment)

      has_one_attached(:cover)
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]
    end
  end

  describe "an attachment resource" do
    test "with the same record type twice does not compile" do
      error =
        compile_attachment(:twice_type, """
        host "post", AshStorage.Test.Post
        host "post", AshStorage.Test.Comment
        """)

      assert error.path == [:attachment, :host]

      assert error.message =~
               ~s(lists the record type "post" more than once. Each host needs a different record type)
    end

    test "with the same resource twice does not compile" do
      error =
        compile_attachment(:twice_resource, """
        host "post", AshStorage.Test.Post
        host "article", AshStorage.Test.Post
        """)

      assert error.path == [:attachment, :host]
      assert error.message =~ "lists AshStorage.Test.Post more than once"
    end

    test "with both host and belongs_to_resource does not compile" do
      error =
        compile_attachment(:both, """
        host "post", AshStorage.Test.Post
        belongs_to_resource :comment, AshStorage.Test.Comment
        """)

      assert error.path == [:attachment, :host]
      assert error.message =~ "has both `host` and `belongs_to_resource` entries"
    end

    test "with an empty record type does not compile" do
      error = compile_attachment(:empty, ~s(host "", AshStorage.Test.Post))

      assert error.message =~ "lists AshStorage.Test.Post with an empty record type"
    end
  end

  describe "a host its attachment resource does not list" do
    test "does not compile, and shows the host line to add" do
      error = compile_host(:unlisted_post, __MODULE__.Polymorphic.Attachment)

      assert error.path == [:storage, :attachment_resource]

      assert error.message == """
             AshStorage.AttachmentHostsTest.UnlistedPost attaches files through AshStorage.AttachmentHostsTest.Polymorphic.Attachment, which stores
             the owner of each row as a record type and does not list AshStorage.AttachmentHostsTest.UnlistedPost.
             Add it to that resource's `attachment` section:

                 host "unlisted_post", AshStorage.AttachmentHostsTest.UnlistedPost

             The first argument is stored in each attachment row's `record_type`.
             To keep rows written before this was required, use the value they have:

                 host "Elixir.AshStorage.AttachmentHostsTest.UnlistedPost", AshStorage.AttachmentHostsTest.UnlistedPost
             """
    end

    test "with belongs_to_resource does not compile, and shows the entry to add" do
      error = compile_host(:unkeyed_post, __MODULE__.Keyed.Attachment)

      assert error.path == [:storage, :attachment_resource]

      assert error.message == """
             AshStorage.AttachmentHostsTest.UnkeyedPost attaches files through AshStorage.AttachmentHostsTest.Keyed.Attachment, which has
             `belongs_to_resource` for other resources only. Add
             `belongs_to_resource :unkeyed_post, AshStorage.AttachmentHostsTest.UnkeyedPost` to it, or use another attachment
             resource.
             """
    end
  end

  describe "a host that sets `blob_resource`" do
    test "does not compile, and shows the line to delete" do
      error =
        compile_error(
          host(
            __MODULE__.NamingPost,
            "blob_resource AshStorage.Test.Blob\n has_one_attached :cover"
          )
        )

      assert error.path == [:storage, :blob_resource]
      assert error.module == __MODULE__.NamingPost

      assert error.message == """
             A host no longer names its blob resource: it uses the one its `attachment_resource` names. Delete this line from the `storage` section:

                 blob_resource AshStorage.Test.Blob
             """
    end
  end

  describe "a host listed with its module name" do
    test "loads rows written before 1.0, and writes the same value" do
      post = Ash.create!(LegacyPost, %{})

      {:ok, upload} =
        Operations.prepare_direct_upload(LegacyPost, :cover, filename: "old.txt", byte_size: 5)

      blob = AshStorage.Test.Helpers.prepared_blob!(upload, AshStorage.Test.Blob)

      {:ok, _} =
        AshStorage.Service.Test.upload(
          blob.key,
          source("old"),
          AshStorage.Service.Context.new([])
        )

      # a row as 0.x wrote it
      Ash.Seed.seed!(__MODULE__.Legacy.Attachment, %{
        name: "cover",
        record_type: to_string(LegacyPost),
        record_id: post.id,
        blob_id: blob.id
      })

      post = Ash.load!(post, [:cover_url, cover: [:url, :blob]])
      assert post.cover.blob.id == blob.id
      assert post.cover_url == "http://test.local/storage/#{blob.key}"
      assert post.cover.url == post.cover_url

      {:ok, %{attachment: attachment}} = Operations.attach(post, :cover, "new", filename: "n.txt")
      assert attachment.record_type == to_string(LegacyPost)
      assert AshStorage.Info.record_type(LegacyPost) == to_string(LegacyPost)
    end
  end

  # Compiles an attachment resource with `entries` in its `attachment`
  # section and returns the error its compile raises
  defp compile_attachment(name, entries) do
    Module.concat(__MODULE__, Macro.camelize("#{name}_attachment"))
    |> resource([AshStorage.AttachmentResource], """
    attachment do
      blob_resource AshStorage.Test.Blob
      #{entries}
    end
    """)
    |> compile_error()
  end

  # Compiles a host over `attachment` and returns the error its compile raises
  defp compile_host(name, attachment) do
    Module.concat(__MODULE__, Macro.camelize("#{name}"))
    |> host("has_one_attached :cover", attachment: attachment)
    |> compile_error()
  end
end
