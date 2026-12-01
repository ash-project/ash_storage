defmodule AshStorage.MultitenancyTest do
  use AshStorage.StorageCase, async: false

  alias AshStorage.Operations

  # Context multitenancy on the host, the blob and the attachment resource.
  # The analyzer test relies on the matrix host's `:doc` attachment writing
  # the analyzer's `line_count` to `lines`.
  alias AshStorage.Test.Matrix.Context.{Attachment, Post}

  setup do
    %{tenant1: Ash.UUID.generate(), tenant2: Ash.UUID.generate()}
  end

  describe "Operations.attach with tenant" do
    test "isolates data between tenants", %{tenant1: tenant1, tenant2: tenant2} do
      post1 = Ash.create!(Post, %{slug: "post1"}, tenant: tenant1)
      post2 = Ash.create!(Post, %{slug: "post2"}, tenant: tenant2)

      {:ok, %{blob: blob1}} =
        Operations.attach(post1, :plain, "tenant1 data", filename: "t1.txt", tenant: tenant1)

      {:ok, %{blob: blob2}} =
        Operations.attach(post2, :plain, "tenant2 data", filename: "t2.txt", tenant: tenant2)

      assert [att1] = Attachment |> Ash.Query.set_tenant(tenant1) |> Ash.read!()
      assert att1.blob_id == blob1.id

      assert [att2] = Attachment |> Ash.Query.set_tenant(tenant2) |> Ash.read!()
      assert att2.blob_id == blob2.id
    end
  end

  describe "async analyzer write_attributes with tenant" do
    test "writes analyzer results to the parent record in the tenant", %{tenant1: tenant1} do
      post = Ash.create!(Post, %{slug: "test"}, tenant: tenant1)

      {:ok, %{blob: blob}} =
        Operations.attach(post, :doc, "hello\nworld\n",
          filename: "hello.txt",
          content_type: "text/plain",
          tenant: tenant1
        )

      # Reset lines and run analyzer again to simulate async behavior
      post
      |> Ash.Changeset.for_update(:update, %{}, tenant: tenant1)
      |> Ash.Changeset.force_change_attribute(:lines, nil)
      |> Ash.update!()

      {:ok, blob} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)

      analyzer_key = to_string(AshStorage.Test.TestAnalyzer)
      assert blob.analyzers[analyzer_key]["status"] == "complete"
      assert blob.metadata["line_count"] == 3

      post = Ash.get!(Post, post.id, tenant: tenant1)
      assert post.lines == 3
    end
  end

  describe "URLs inside a tenant" do
    for config <- [:context, :attribute] do
      test "the URL and an on-demand variant's URL load under #{config}" do
        m = AshStorage.Test.MatrixConfig.build(unquote(config))
        post = Ash.create!(m.post, %{slug: "lazy"}, m.caller)

        {:ok, _} =
          Operations.attach(
            post,
            :lazy,
            "hello",
            [filename: "hello.txt", content_type: "text/plain"] ++ m.caller
          )

        post = Ash.load!(post, [:lazy_url, :lazy_upper_url], m.caller)

        assert "http://test.local/storage/" <> _ = post.lazy_url
        assert "http://test.local/storage/" <> _ = post.lazy_upper_url
      end
    end
  end
end
