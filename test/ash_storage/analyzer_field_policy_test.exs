defmodule AshStorage.AnalyzerFieldPolicyTest do
  use ExUnit.Case, async: false

  alias AshStorage.Operations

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
      blob_resource(AshStorage.AnalyzerFieldPolicyTest.HiddenTypeBlob)
      belongs_to_resource(:post, AshStorage.AnalyzerFieldPolicyTest.HiddenTypePost)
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
      service(:test)
      blob_resource(AshStorage.AnalyzerFieldPolicyTest.HiddenTypeBlob)
      attachment_resource(AshStorage.AnalyzerFieldPolicyTest.HiddenTypeAttachment)

      has_one_attached :document do
        analyzer(AshStorage.Test.TestAnalyzer)
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]
    end
  end

  setup do
    AshStorage.Service.Test.start()
    AshStorage.Service.Test.reset!()
    :ok
  end

  test "an eager analyzer stays pending, and does not run, when the content type is hidden" do
    post = Ash.create!(HiddenTypePost, %{})

    {:ok, %{blob: blob}} =
      Operations.attach(post, :document, "one\ntwo",
        filename: "doc.txt",
        content_type: "text/plain",
        actor: %{id: 1}
      )

    stored = Ash.get!(HiddenTypeBlob, blob.id, authorize?: false)

    assert stored.content_type == "text/plain"
    assert stored.ash_storage["analyzers"]["test_analyzer"] == %{"status" => "pending"}
  end
end
