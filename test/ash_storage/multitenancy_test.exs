defmodule AshStorage.MultitenancyTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [signing_secret: 0]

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

  describe "URLs inside a tenant" do
    for config <- [:context, :attribute] do
      test "the URL and an on-demand variant's URL load under #{config}, naming the tenant" do
        m = AshStorage.Test.MatrixConfig.build(unquote(config))
        post = Ash.create!(m.post, %{slug: "lazy"}, m.caller)

        {:ok, %{blob: blob}} =
          Operations.attach(
            post,
            :lazy,
            "hello",
            [filename: "hello.txt", content_type: "text/plain"] ++ m.caller
          )

        post = Ash.load!(post, [:lazy_url, :lazy_upper_url], m.caller)

        # the attachment serves through the application
        for url <- [post.lazy_url, post.lazy_upper_url] do
          assert ["", "blobs", token, _name] = String.split(url, "/")

          assert {:ok, claims} =
                   AshStorage.Token.verify(token, signing_secret(), purpose: :serve_blob)

          assert claims["b"] == to_string(blob.id)
          assert claims["n"] == AshStorage.Pipeline.Scope.to_tenant(m.caller[:tenant], m.blob)
        end
      end
    end
  end
end
