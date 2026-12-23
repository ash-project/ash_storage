defmodule AshStorage.EnsureVariantTest do
  # `AshStorage.Operations.ensure_variant/4`: a variant generated now, for
  # both cardinalities, and who it reads and writes as
  use AshStorage.StorageCase, async: false

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources, host: AshStorage.EnsureVariantTest.Post
  end

  # A transform that fails with a text
  defmodule TextFailure do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def transform(_source_path, _dest_path, _opts), do: {:error, "the image is too large"}
  end

  # A transform that fails with an exception it returns, as image libraries do
  defmodule ExceptionFailure do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def transform(_source_path, _dest_path, _opts),
      do: {:error, %RuntimeError{message: "the decoder gave up"}}
  end

  # A transform that fails with a text longer than a row keeps
  defmodule LongFailure do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def transform(_source_path, _dest_path, _opts), do: {:error, String.duplicate("e", 2000)}
  end

  # Blob rows that no call that authorizes may write, the library's
  # included; reads through the host
  defmodule HostOnlyStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.EnsureVariantTest.HostOnlyPost,
      policies: :host_reads_only,
      attachments: [:doc]
  end

  # Rows that need an actor, for reads and writes alike
  defmodule ActorStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.EnsureVariantTest.ActorPost,
      policies: :actor
  end

  # A variant that calls a `String` function on the content type
  defmodule TextVariant do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(content_type), do: String.starts_with?(content_type, "text/")

    @impl true
    def transform(source, dest, _opts) do
      File.write!(dest, String.upcase(File.read!(source)))
      {:ok, %{}}
    end
  end

  # A blob resource whose content type no caller may read
  defmodule HiddenTypeBlob do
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
      signing_secret "ash-storage-test-signing-secret-0123456789"
    end

    services do
      service :test, {AshStorage.Service.Test, []}
    end

    policies do
      policy always() do
        authorize_if always()
      end
    end

    field_policies do
      field_policy :content_type do
        forbid_if always()
      end

      field_policy :* do
        authorize_if always()
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule HiddenTypeAttachment do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage.AttachmentResource]

    ets do
      private? true
    end

    attachment do
      blob_resource AshStorage.EnsureVariantTest.HiddenTypeBlob
      belongs_to_resource :post, AshStorage.EnsureVariantTest.HiddenTypePost
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule HiddenTypePost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service :test
      serve_through :app
      blob_resource AshStorage.EnsureVariantTest.HiddenTypeBlob
      attachment_resource AshStorage.EnsureVariantTest.HiddenTypeAttachment

      has_one_attached :doc do
        variant :upper, AshStorage.EnsureVariantTest.TextVariant, generate: :on_demand
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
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
      service :test
      serve_through :app
      blob_resource AshStorage.EnsureVariantTest.Storage.Blob
      attachment_resource AshStorage.EnsureVariantTest.Storage.Attachment

      has_one_attached :doc do
        variant :upper, AshStorage.Test.UppercaseVariant, generate: :on_demand
        variant :broken, AshStorage.Test.FailingVariant, generate: :on_demand
        variant :too_large, AshStorage.EnsureVariantTest.TextFailure, generate: :on_demand
        variant :undecodable, AshStorage.EnsureVariantTest.ExceptionFailure, generate: :on_demand
        variant :long_error, AshStorage.EnsureVariantTest.LongFailure, generate: :on_demand
      end

      has_one_attached :eager_doc do
        variant :too_large, AshStorage.EnsureVariantTest.TextFailure, generate: :eager
      end

      has_one_attached :eager_undecodable do
        variant :undecodable, AshStorage.EnsureVariantTest.ExceptionFailure, generate: :eager
      end

      has_many_attached :docs do
        variant :upper, AshStorage.Test.UppercaseVariant, generate: :on_demand
        variant :broken, AshStorage.Test.FailingVariant, generate: :on_demand
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]
    end
  end

  for {name, storage} <- [HostOnlyPost: HostOnlyStorage, ActorPost: ActorStorage] do
    defmodule Module.concat(__MODULE__, name) do
      @moduledoc false
      use Ash.Resource,
        domain: AshStorage.Test.OpenDomain,
        data_layer: Ash.DataLayer.Ets,
        extensions: [AshStorage]

      ets do
        private? true
      end

      storage do
        service :test
        serve_through :app
        blob_resource Module.concat(storage, Blob)
        attachment_resource Module.concat(storage, Attachment)

        has_one_attached :doc do
          variant :upper, AshStorage.Test.UppercaseVariant, generate: :on_demand
        end
      end

      attributes do
        uuid_primary_key :id
      end

      actions do
        defaults [:read, :destroy, create: []]
      end
    end
  end

  defp post!(resource \\ Post), do: Ash.create!(resource, %{}, authorize?: false)

  defp attach!(post, name, content, content_type \\ "text/plain", opts \\ []) do
    {:ok, %{blob: blob}} =
      Operations.attach(
        post,
        name,
        content,
        [filename: "f.txt", content_type: content_type, authorize?: false] ++ opts
      )

    blob
  end

  defp variant_rows(blob_resource \\ Storage.Blob) do
    blob_resource
    |> Ash.Query.filter(not is_nil(variant_of_blob_id))
    |> Ash.read!(action: :read_blobs, authorize?: false)
  end

  describe "a has_one_attached" do
    test "generates the variant and returns it ready" do
      post = post!()
      blob = attach!(post, :doc, "hello")

      assert {:ok, variant} = Operations.ensure_variant(post, :doc, :upper)
      assert variant.variant_status == :ready
      assert variant.variant_of_blob_id == blob.id
      assert Store.download(variant.key, []) == {:ok, "HELLO"}
    end

    test "returns a ready variant without generating it again" do
      post = post!()
      attach!(post, :doc, "hello")

      {:ok, first} = Operations.ensure_variant(post, :doc, :upper)
      {:ok, second} = Operations.ensure_variant(post, :doc, :upper)

      assert second.id == first.id
      assert second.key == first.key
      assert length(variant_rows()) == 1
    end

    test "returns nil when nothing is attached" do
      assert Operations.ensure_variant(post!(), :doc, :upper) == {:ok, nil}
      assert variant_rows() == []
    end

    test "returns nil for a file the variant does not accept, and writes no row" do
      post = post!()
      attach!(post, :doc, "png", "image/png")

      assert Operations.ensure_variant(post, :doc, :upper) == {:ok, nil}
      assert variant_rows() == []
    end

    test "returns nil, and writes no row, for a file whose content type the caller may not read" do
      post = post!(HiddenTypePost)
      attach!(post, :doc, "hello")

      assert Operations.ensure_variant(post, :doc, :upper, authorize?: true) == {:ok, nil}
      assert variant_rows(HiddenTypeBlob) == []

      # a call that does not authorize reads it, and gets the variant
      assert {:ok, %{variant_status: :ready}} =
               Operations.ensure_variant(post, :doc, :upper, authorize?: false)
    end

    test "reads the attachment again, whatever the record has loaded" do
      post = post!()
      attach!(post, :doc, "old")
      loaded = Ash.load!(post, doc: :blob)

      new = attach!(post, :doc, "new")

      assert {:ok, variant} = Operations.ensure_variant(loaded, :doc, :upper)
      assert variant.variant_of_blob_id == new.id
      assert Store.download(variant.key, []) == {:ok, "NEW"}
    end

    test "takes a failed row over at once" do
      post = post!()
      attach!(post, :doc, "hello")
      {:ok, ready} = Operations.ensure_variant(post, :doc, :upper)

      # failed a moment ago, long before `variant_timeout` has passed
      Ash.Seed.update!(ready, %{
        variant_status: :failed,
        state: :pending,
        ash_storage: %{"v" => 1, "variant" => %{"error" => "earlier"}}
      })

      assert {:ok, variant} = Operations.ensure_variant(post, :doc, :upper)
      assert variant.id == ready.id
      assert variant.variant_status == :ready
      refute variant.key == ready.key
      assert Store.download(variant.key, []) == {:ok, "HELLO"}
    end

    test "returns the failure and leaves the row failed" do
      post = post!()
      attach!(post, :doc, "hello")

      assert {:error, %AshStorage.Error.VariantUnavailable{reason: :transform_failed} = error} =
               Operations.ensure_variant(post, :doc, :broken)

      assert error.variant == :broken
      assert [%{variant_status: :failed}] = variant_rows()
    end

    test "a transform's text is the error's detail, and the row keeps it" do
      post = post!()
      source = attach!(post, :doc, "hello")

      assert {:error, %AshStorage.Error.VariantUnavailable{} = error} =
               Operations.ensure_variant(post, :doc, :too_large)

      assert error.blob_id == source.id
      assert error.variant == :too_large
      assert error.reason == :transform_failed
      assert error.detail == "the image is too large"

      assert Exception.message(error) ==
               "the variant :too_large of the blob #{inspect(source.id)} is not available: " <>
                 ":transform_failed, the image is too large"

      # nothing of the source's row or the service is in it
      refute inspect(error) =~ source.key
      refute inspect(error) =~ "hello"

      assert [%{variant_status: :failed} = row] = variant_rows()
      assert row.ash_storage["variant"]["error"] == "the image is too large"
    end

    test "an eager variant whose transform fails fails the attach with the same error" do
      post = post!()

      assert {:error,
              %Ash.Error.Invalid{errors: [%AshStorage.Error.VariantUnavailable{} = error]}} =
               Operations.attach(post, :eager_doc, "hello", filename: "f.txt", authorize?: false)

      assert error.variant == :too_large
      assert error.reason == :transform_failed
      assert error.detail == "the image is too large"
    end

    test "an exception a transform returns is the transform's failure, with its message" do
      post = post!()
      source = attach!(post, :doc, "hello")

      assert {:error, %AshStorage.Error.VariantUnavailable{} = error} =
               Operations.ensure_variant(post, :doc, :undecodable)

      assert error.blob_id == source.id
      assert error.reason == :transform_failed
      assert error.detail == "the decoder gave up"

      assert [%{variant_status: :failed} = row] = variant_rows()
      assert row.ash_storage["variant"]["error"] == "the decoder gave up"
    end

    test "an eager variant whose transform returns an exception fails the attach as invalid" do
      post = post!()

      assert {:error,
              %Ash.Error.Invalid{errors: [%AshStorage.Error.VariantUnavailable{} = error]}} =
               Operations.attach(post, :eager_undecodable, "hello",
                 filename: "f.txt",
                 authorize?: false
               )

      assert error.variant == :undecodable
      assert error.reason == :transform_failed
      assert error.detail == "the decoder gave up"
    end

    test "a long error is cut in the detail as the row keeps it" do
      post = post!()
      attach!(post, :doc, "hello")

      assert {:error, %AshStorage.Error.VariantUnavailable{} = error} =
               Operations.ensure_variant(post, :doc, :long_error)

      assert error.detail == String.duplicate("e", 500)

      assert [%{variant_status: :failed} = row] = variant_rows()
      assert row.ash_storage["variant"]["error"] == error.detail
    end
  end

  describe "a has_many_attached" do
    test "returns the variants of the files it accepts, in the attachment's order" do
      post = post!()
      first = attach!(post, :docs, "one")
      attach!(post, :docs, "png", "image/png")
      third = attach!(post, :docs, "three")

      assert {:ok, variants} = Operations.ensure_variant(post, :docs, :upper)

      # the order the attachment loads the files in, the png left out
      expected = %{first.id => "ONE", third.id => "THREE"}

      order =
        Ash.load!(post, :docs).docs
        |> Enum.map(& &1.blob_id)
        |> Enum.filter(&Map.has_key?(expected, &1))

      assert Enum.map(variants, & &1.variant_of_blob_id) == order

      assert Enum.map(variants, &elem(Store.download(&1.key, []), 1)) ==
               Enum.map(order, &expected[&1])
    end

    test "returns an empty list when nothing is attached" do
      assert Operations.ensure_variant(post!(), :docs, :upper) == {:ok, []}
    end

    test "stops at the first failure" do
      post = post!()
      attach!(post, :docs, "one")
      attach!(post, :docs, "two")

      assert {:error, %AshStorage.Error.VariantUnavailable{reason: :transform_failed} = error} =
               Operations.ensure_variant(post, :docs, :broken)

      assert error.variant == :broken
      assert [%{variant_status: :failed}] = variant_rows()
    end
  end

  describe "names and options" do
    test "an attachment or a variant the resource does not declare is an error" do
      post = post!()

      assert {:error, %AshStorage.Error.NotDeclared{kind: :attachment, name: :nothing}} =
               Operations.ensure_variant(post, :nothing, :upper)

      assert {:error, %AshStorage.Error.NotDeclared{kind: :variant, name: :nothing} = error} =
               Operations.ensure_variant(post, :doc, :nothing)

      assert error.resource == post.__struct__
    end

    test "`:wait_seconds` must be a non-negative integer" do
      post = post!()

      for value <- [-1, 1.5, "15", nil] do
        assert_raise ArgumentError, ~r/invalid :wait_seconds option/, fn ->
          Operations.ensure_variant(post, :doc, :upper, wait_seconds: value)
        end
      end
    end
  end

  describe "authorization" do
    test "the attachment is read as the caller" do
      post = post!(__MODULE__.ActorPost)
      attach!(post, :doc, "hello")

      assert {:error, %Ash.Error.Forbidden{}} =
               Operations.ensure_variant(post, :doc, :upper, authorize?: true)

      assert variant_rows(ActorStorage.Blob) == []

      assert {:ok, %{variant_status: :ready}} =
               Operations.ensure_variant(post, :doc, :upper, actor: %{id: 1}, authorize?: true)
    end

    test "the variant's row is written as the library's calls write it" do
      post = post!(__MODULE__.HostOnlyPost)
      attach!(post, :doc, "hello")

      # the caller may read the attachment through the host; a write that
      # authorizes is refused
      assert {:ok, %{variant_status: :ready} = variant} =
               Operations.ensure_variant(post, :doc, :upper, authorize?: true)

      assert Store.download(variant.key, []) == {:ok, "HELLO"}
    end
  end
end
