defmodule AshStorage.UrlAuthorizationTest do
  # The URL calculations see the attachment and blob rows the reader may read,
  # by the read policies of the attachment and blob resources.
  use AshStorage.StorageCase, async: false

  alias AshStorage.Operations

  @owner %{id: "owner"}
  @stranger %{id: "stranger"}

  # Blob rows anyone may read, except files named secret.txt
  defmodule Blob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshStorage.BlobResource]

    ets do
      private? true
    end

    blob do
    end

    services do
      service :test, {AshStorage.Service.Test, []}
    end

    policies do
      bypass AshStorage.Checks.AshStorageInteraction do
        authorize_if always()
      end

      policy action_type(:read) do
        authorize_if expr(filename != "secret.txt")
        authorize_if accessing_from(AshStorage.UrlAuthorizationTest.Blob, :variants)
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  # Attachment rows only their post's owner may read
  defmodule Attachment do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshStorage.AttachmentResource]

    ets do
      private? true
    end

    attachment do
      blob_resource(AshStorage.UrlAuthorizationTest.Blob)
      belongs_to_resource(:post, AshStorage.UrlAuthorizationTest.Post)
    end

    policies do
      bypass AshStorage.Checks.AshStorageInteraction do
        authorize_if always()
      end

      policy action_type(:read) do
        authorize_if expr(post.owner == ^actor(:id))
      end
    end

    attributes do
      uuid_primary_key :id
    end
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
      blob_resource(AshStorage.UrlAuthorizationTest.Blob)
      attachment_resource(AshStorage.UrlAuthorizationTest.Attachment)

      has_one_attached :doc do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end

      has_many_attached :docs do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :owner, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, create: [:owner]]
    end
  end

  # Blob rows a read may see only with `may_read` in its shared context, and
  # variant rows only an actor with `sees_variants` may see
  defmodule ContextBlob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshStorage.BlobResource]

    ets do
      private? true
    end

    blob do
    end

    services do
      service :test, {AshStorage.Service.Test, []}
    end

    policies do
      bypass AshStorage.Checks.AshStorageInteraction do
        authorize_if always()
      end

      policy action_type(:read) do
        forbid_unless context_equals([:shared, :may_read], true)
        authorize_if expr(is_nil(variant_of_blob_id))
        authorize_if actor_attribute_equals(:sees_variants, true)
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule ContextAttachment do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage.AttachmentResource]

    ets do
      private? true
    end

    attachment do
      blob_resource(AshStorage.UrlAuthorizationTest.ContextBlob)
      belongs_to_resource(:post, AshStorage.UrlAuthorizationTest.ContextPost)
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule ContextPost do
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
      blob_resource(AshStorage.UrlAuthorizationTest.ContextBlob)
      attachment_resource(AshStorage.UrlAuthorizationTest.ContextAttachment)

      has_one_attached :doc do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]
    end
  end

  # Rows readable only through the host record, and a host only an actor may
  # read. The test relies on the matrix host's `:lazy` attachment, whose
  # `:upper` variant is generated on demand, through the application.
  defmodule Closed do
    @moduledoc false
    use AshStorage.Test.MatrixResources,
      domain: AshStorage.Test.OpenDomain,
      policies: :through_host
  end

  # Attachment rows only an admin may read, by a check that is not a filter
  defmodule AdminAttachment do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshStorage.AttachmentResource]

    ets do
      private? true
    end

    attachment do
      blob_resource(AshStorage.Test.Blob)
      belongs_to_resource(:post, AshStorage.UrlAuthorizationTest.AdminPost)
    end

    policies do
      bypass AshStorage.Checks.AshStorageInteraction do
        authorize_if always()
      end

      policy action_type(:read) do
        authorize_if actor_attribute_equals(:role, :admin)
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule AdminPost do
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
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.UrlAuthorizationTest.AdminAttachment)
      has_one_attached(:doc)
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]
    end
  end

  @urls [:doc_url, :docs_urls, :doc_upper_url, :docs_upper_urls]

  defp post_with_files!(filename) do
    post = Ash.create!(Post, %{owner: @owner.id})

    for name <- [:doc, :docs] do
      {:ok, _} =
        Operations.attach(post, name, "text",
          filename: filename,
          content_type: "text/plain",
          actor: @owner
        )
    end

    post
  end

  defp url?(url), do: is_binary(url) and String.starts_with?(url, "http://test.local/storage/")

  test "a reader the attachment policy refuses gets no URL" do
    post = post_with_files!("doc.txt")

    loaded = Ash.load!(post, @urls, actor: @stranger)

    assert loaded.doc_url == nil
    assert loaded.docs_urls == []
    assert loaded.doc_upper_url == nil
    assert loaded.docs_upper_urls == []
  end

  test "the owner gets every URL" do
    post = post_with_files!("doc.txt")

    loaded = Ash.load!(post, @urls, actor: @owner)

    assert url?(loaded.doc_url)
    assert [docs_url] = loaded.docs_urls
    assert url?(docs_url)
    assert url?(loaded.doc_upper_url)
    assert [docs_upper_url] = loaded.docs_upper_urls
    assert url?(docs_upper_url)

    assert [_] =
             Ash.load!(post, [doc: [blob: :variants]], authorize?: false).doc.blob.variants
  end

  test "a file whose blob the reader may not read has no URL" do
    post = post_with_files!("secret.txt")

    loaded = Ash.load!(post, @urls, actor: @owner)

    assert loaded.doc_url == nil
    assert loaded.docs_urls == [nil]
    assert loaded.doc_upper_url == nil
    assert loaded.docs_upper_urls == [nil]

    assert [attachment, _] = Ash.read!(Attachment, actor: @owner, load: :url)
    assert attachment.url == nil
  end

  test "the attachment resource's url follows the blob's read policy" do
    post_with_files!("doc.txt")

    assert [attachment, _] = Ash.read!(Attachment, actor: @owner, load: :url)
    assert url?(attachment.url)

    assert [] = Ash.read!(Attachment, actor: @stranger, load: :url)
  end

  test "with rows readable through the host, every reader of the host gets the URL" do
    post = Ash.create!(Closed.Post, %{slug: "closed"}, actor: @owner)

    {:ok, _} =
      Operations.attach(post, :lazy, "text",
        filename: "doc.txt",
        content_type: "text/plain",
        actor: @owner
      )

    loaded = Ash.load!(post, [:lazy_url, :lazy_upper_url], actor: @stranger)

    assert "/blobs/" <> _ = loaded.lazy_url
    assert "/blobs/" <> _ = loaded.lazy_upper_url

    # the read generates nothing: the first request to the URL does
    assert [] =
             Ash.load!(post, [lazy: [blob: :all_variants]], authorize?: false).lazy.blob.all_variants
  end

  test "a variant's URL from the service reads the variant's row as the reader" do
    m = AshStorage.Test.MatrixConfig.build(:actor)
    post = Ash.create!(m.post, %{slug: "reader"}, m.caller)

    {:ok, _} =
      Operations.attach(
        post,
        :files,
        "text",
        [filename: "doc.txt", content_type: "text/plain"] ++ m.caller
      )

    # the blob resource lets only an actor read its rows
    assert [url] = Ash.load!(post, :files_upper_urls, m.caller).files_upper_urls
    assert url?(url)
  end

  describe "a variant's URL from the service" do
    setup do
      post = Ash.create!(ContextPost, %{})

      {:ok, _} =
        Operations.attach(post, :doc, "text", filename: "doc.txt", content_type: "text/plain")

      %{post: post}
    end

    test "is read with the read's shared context, as the attachment's URL is", %{post: post} do
      reader = %{id: "reader", sees_variants: true}
      context = %{shared: %{may_read: true}}

      loaded = Ash.load!(post, [:doc_url, :doc_upper_url], actor: reader, context: context)
      assert url?(loaded.doc_url)
      assert url?(loaded.doc_upper_url)

      for url <- [:doc_url, :doc_upper_url] do
        assert {:error, %Ash.Error.Forbidden{}} = Ash.load(post, url, actor: reader)
      end
    end

    test "is nil for a reader a filter hides the variant's row from", %{post: post} do
      context = %{shared: %{may_read: true}}

      hidden =
        Ash.load!(post, [:doc_url, :doc_upper_url],
          actor: %{id: "reader", sees_variants: false},
          context: context
        )

      assert url?(hidden.doc_url)
      assert hidden.doc_upper_url == nil

      shown =
        Ash.load!(post, :doc_upper_url,
          actor: %{id: "reader", sees_variants: true},
          context: context
        )

      assert url?(shown.doc_upper_url)
    end
  end

  test "a refusal that is not a filter fails the read" do
    post = Ash.create!(AdminPost, %{})
    {:ok, _} = Operations.attach(post, :doc, "text", filename: "doc.txt", actor: @owner)

    assert {:error, %Ash.Error.Forbidden{}} = Ash.load(post, :doc_url, actor: @owner)

    assert url?(Ash.load!(post, :doc_url, actor: %{id: "admin", role: :admin}).doc_url)
  end
end
