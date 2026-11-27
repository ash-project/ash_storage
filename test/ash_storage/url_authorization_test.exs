defmodule AshStorage.UrlAuthorizationTest do
  # The URL calculations see the attachment and blob rows the reader may read,
  # by the read policies of the attachment and blob resources.
  use ExUnit.Case, async: false

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store

  @owner %{id: "owner"}
  @stranger %{id: "stranger"}

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered? true
    end
  end

  # Blob rows anyone may read, except files named secret.txt
  defmodule Blob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.UrlAuthorizationTest.Domain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshStorage.BlobResource]

    ets do
      private? true
    end

    blob do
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
      domain: AshStorage.UrlAuthorizationTest.Domain,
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
      domain: AshStorage.UrlAuthorizationTest.Domain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service({AshStorage.Service.Test, []})
      blob_resource(AshStorage.UrlAuthorizationTest.Blob)
      attachment_resource(AshStorage.UrlAuthorizationTest.Attachment)

      has_one_attached :doc do
        variant(:upper, AshStorage.Test.UppercaseVariant)
      end

      has_many_attached :docs do
        variant(:upper, AshStorage.Test.UppercaseVariant)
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

  # Rows readable only through the host record, and a host only an actor may
  # read
  defmodule ClosedBlob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.UrlAuthorizationTest.Domain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshStorage.BlobResource]

    ets do
      private? true
    end

    blob do
    end

    policies do
      bypass AshStorage.Checks.AshStorageInteraction do
        authorize_if always()
      end

      policy action_type(:read) do
        authorize_if accessing_from(AshStorage.UrlAuthorizationTest.ClosedAttachment, :blob)
        authorize_if accessing_from(AshStorage.UrlAuthorizationTest.ClosedBlob, :variants)
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule ClosedAttachment do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.UrlAuthorizationTest.Domain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshStorage.AttachmentResource]

    ets do
      private? true
    end

    attachment do
      blob_resource(AshStorage.UrlAuthorizationTest.ClosedBlob)
      belongs_to_resource(:post, AshStorage.UrlAuthorizationTest.ClosedPost)
    end

    policies do
      bypass AshStorage.Checks.AshStorageInteraction do
        authorize_if always()
      end

      policy action_type(:read) do
        authorize_if accessing_from(AshStorage.UrlAuthorizationTest.ClosedPost, :doc)
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule ClosedPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.UrlAuthorizationTest.Domain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service({AshStorage.Service.Test, []})
      blob_resource(AshStorage.UrlAuthorizationTest.ClosedBlob)
      attachment_resource(AshStorage.UrlAuthorizationTest.ClosedAttachment)

      has_one_attached :doc do
        variant(:upper, AshStorage.Test.UppercaseVariant)
      end
    end

    policies do
      policy always() do
        authorize_if actor_present()
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]
    end
  end

  # Attachment rows only an admin may read, by a check that is not a filter
  defmodule AdminAttachment do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.UrlAuthorizationTest.Domain,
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
      domain: AshStorage.UrlAuthorizationTest.Domain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service({AshStorage.Service.Test, []})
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

  # Attribute multitenancy on all three, no policies
  defmodule TenantBlob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.UrlAuthorizationTest.Domain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage.BlobResource]

    ets do
      private? true
    end

    multitenancy do
      strategy :attribute
      attribute :org_id
    end

    blob do
    end

    attributes do
      uuid_primary_key :id
      attribute :org_id, :string, allow_nil?: false, public?: true
    end
  end

  defmodule TenantAttachment do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.UrlAuthorizationTest.Domain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage.AttachmentResource]

    ets do
      private? true
    end

    multitenancy do
      strategy :attribute
      attribute :org_id
    end

    attachment do
      blob_resource(AshStorage.UrlAuthorizationTest.TenantBlob)
      belongs_to_resource(:post, AshStorage.UrlAuthorizationTest.TenantPost)
    end

    attributes do
      uuid_primary_key :id
      attribute :org_id, :string, allow_nil?: false, public?: true
    end
  end

  defmodule TenantPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.UrlAuthorizationTest.Domain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    multitenancy do
      strategy :attribute
      attribute :org_id
    end

    storage do
      service({AshStorage.Service.Test, []})
      blob_resource(AshStorage.UrlAuthorizationTest.TenantBlob)
      attachment_resource(AshStorage.UrlAuthorizationTest.TenantAttachment)

      has_one_attached :doc do
        variant(:upper, AshStorage.Test.UppercaseVariant)
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :org_id, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, create: []]
    end
  end

  @urls [:doc_url, :docs_urls, :doc_upper_url, :docs_upper_urls]

  setup do
    Store.reset!()
    :ok
  end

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

  test "the owner gets every URL, the variants generated for them" do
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
    post = post_with_files!("doc.txt")

    assert [attachment, _] = Ash.read!(Attachment, actor: @owner, load: :url)
    assert url?(attachment.url)

    assert [] = Ash.read!(Attachment, actor: @stranger, load: :url)
  end

  test "with rows readable through the host, every reader of the host gets the URL" do
    post = Ash.create!(ClosedPost, %{}, actor: @owner)

    {:ok, _} =
      Operations.attach(post, :doc, "text",
        filename: "doc.txt",
        content_type: "text/plain",
        actor: @owner
      )

    loaded = Ash.load!(post, [:doc_url, :doc_upper_url], actor: @stranger)

    assert url?(loaded.doc_url)
    assert url?(loaded.doc_upper_url)

    # generated by the read, as one of the library's calls
    assert [_] =
             Ash.load!(post, [doc: [blob: :variants]], authorize?: false).doc.blob.variants
  end

  test "a refusal that is not a filter fails the read" do
    post = Ash.create!(AdminPost, %{})
    {:ok, _} = Operations.attach(post, :doc, "text", filename: "doc.txt", actor: @owner)

    assert {:error, %Ash.Error.Forbidden{}} = Ash.load(post, :doc_url, actor: @owner)

    assert url?(Ash.load!(post, :doc_url, actor: %{id: "admin", role: :admin}).doc_url)
  end

  test "the URLs load inside the tenant" do
    post = Ash.create!(TenantPost, %{}, tenant: "org-1")

    {:ok, _} =
      Operations.attach(post, :doc, "text",
        filename: "doc.txt",
        content_type: "text/plain",
        tenant: "org-1"
      )

    loaded = Ash.load!(post, [:doc_url, :doc_upper_url], tenant: "org-1", actor: @owner)

    assert url?(loaded.doc_url)
    assert url?(loaded.doc_upper_url)
  end
end
