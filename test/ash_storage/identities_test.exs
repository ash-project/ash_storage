defmodule AshStorage.IdentitiesTest do
  # The identities of blob and attachment resources on ETS, where Ash checks
  # them before the insert: one key per service, one variant per source, name
  # and definition, and one row per record and name of a `has_one_attached`.
  use AshStorage.StorageCase, async: false

  alias AshStorage.Operations
  alias AshStorage.Pipeline.{Rows, Scope}
  alias AshStorage.Service.Test, as: Store

  # Storage resources with `belongs_to_resource` for one host, and polymorphic
  # ones for another
  defmodule Keyed do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      services: [elsewhere: {AshStorage.Service.Test, []}],
      host: AshStorage.IdentitiesTest.KeyedPost
  end

  defmodule Polymorphic do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.IdentitiesTest.Keyed.Blob,
      hosts: [{"poly_post", AshStorage.IdentitiesTest.PolyPost}]
  end

  # An attachment resource with two owners
  defmodule TwoOwners do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage.AttachmentResource]

    ets do
      private? true
    end

    attachment do
      blob_resource(AshStorage.IdentitiesTest.Keyed.Blob)
      belongs_to_resource(:post, AshStorage.IdentitiesTest.TwoOwnerPost)
      belongs_to_resource(:page, AshStorage.IdentitiesTest.TwoOwnerPage)
    end

    attributes do
      uuid_primary_key :id
    end
  end

  # Attribute multitenancy, for the same key in two tenants
  defmodule Tenanted do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      multitenancy: :attribute,
      services: [elsewhere: {AshStorage.Service.Test, []}],
      host: AshStorage.IdentitiesTest.TenantPost
  end

  for {name, attachment, extra} <- [
        {KeyedPost, AshStorage.IdentitiesTest.Keyed.Attachment, ""},
        {PolyPost, AshStorage.IdentitiesTest.Polymorphic.Attachment, ""},
        {TwoOwnerPost, AshStorage.IdentitiesTest.TwoOwners, ""},
        {TwoOwnerPage, AshStorage.IdentitiesTest.TwoOwners, ""},
        {TenantPost, AshStorage.IdentitiesTest.Tenanted.Attachment, :tenant}
      ] do
    blob =
      if extra == :tenant,
        do: AshStorage.IdentitiesTest.Tenanted.Blob,
        else: AshStorage.IdentitiesTest.Keyed.Blob

    defmodule Module.concat(__MODULE__, name) do
      @moduledoc false
      use Ash.Resource,
        domain: AshStorage.Test.OpenDomain,
        data_layer: Ash.DataLayer.Ets,
        extensions: [AshStorage]

      ets do
        private? true
      end

      if extra == :tenant do
        multitenancy do
          strategy :attribute
          attribute :org_id
        end
      end

      storage do
        service(:test)
        attachment_resource(attachment)

        has_one_attached :cover do
          variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
        end

        has_many_attached(:docs)

        # a key that is the same for every file
        has_one_attached :fixed do
          path(fn _ctx, _changeset -> "fixed/one" end)
        end

        # the same key on another service
        has_one_attached :fixed_elsewhere do
          service(:elsewhere)
          path(fn _ctx, _changeset -> "fixed/one" end)
        end
      end

      attributes do
        uuid_primary_key :id
        attribute :org_id, :uuid, public?: true
      end

      actions do
        defaults [:read, :destroy, create: [:org_id]]
      end
    end
  end

  # A blob resource whose rows no caller may read, and a host over it with a
  # fixed key: the lookup before an upload must find the key all the same
  defmodule HiddenBlob do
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
      policy action_type(:read) do
        authorize_if expr(false)
      end

      policy action_type([:create, :update, :destroy]) do
        authorize_if always()
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule Hidden do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.IdentitiesTest.HiddenBlob,
      host: AshStorage.IdentitiesTest.HiddenPost
  end

  defmodule HiddenPost do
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
      attachment_resource(AshStorage.IdentitiesTest.Hidden.Attachment)

      has_one_attached :fixed do
        path(fn _ctx, _changeset -> "fixed/hidden" end)
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]
    end
  end

  # Blob resources that declare an identity on `key` alone: one named
  # `:unique_key`, which the library's identity of that name then leaves to
  # it, and one beside the library's. Neither carries the library's message,
  # and both refuse a key that another service uses.
  for {name, identity} <- [KeyOnly: :unique_key, KeyAlso: :unique_bare_key] do
    defmodule Module.concat([__MODULE__, name, Blob]) do
      @moduledoc false
      use Ash.Resource,
        domain: AshStorage.Test.OpenDomain,
        data_layer: Ash.DataLayer.Ets,
        extensions: [AshStorage.BlobResource]

      ets do
        private? true
      end

      blob do
        signing_secret "ash-storage-test-signing-secret-0123456789"
      end

      services do
        service :test, {AshStorage.Service.Test, []}
        service :elsewhere, {AshStorage.Service.Test, []}
      end

      identities do
        identity identity, [:key], pre_check_with: AshStorage.Test.OpenDomain
      end

      attributes do
        uuid_primary_key :id
      end
    end
  end

  defmodule KeyOnly do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.IdentitiesTest.KeyOnly.Blob,
      hosts: [{"key_only_post", AshStorage.IdentitiesTest.KeyOnlyPost}]
  end

  defmodule KeyAlso do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.IdentitiesTest.KeyAlso.Blob,
      hosts: [{"key_also_post", AshStorage.IdentitiesTest.KeyAlsoPost}]
  end

  for name <- ["KeyOnly", "KeyAlso"] do
    defmodule Module.concat(__MODULE__, name <> "Post") do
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
        attachment_resource(Module.concat([AshStorage.IdentitiesTest, name, Attachment]))

        has_one_attached :fixed do
          path(fn _ctx, _changeset -> "fixed/one" end)
        end

        has_one_attached :fixed_elsewhere do
          service(:elsewhere)
          path(fn _ctx, _changeset -> "fixed/one" end)
        end
      end

      attributes do
        uuid_primary_key :id
      end

      actions do
        defaults [:read, create: []]
      end
    end
  end

  # A variant that tells the calling process each time it runs
  defmodule CountingVariant do
    @moduledoc false
    @behaviour AshStorage.Variant

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def transform(source, dest, _opts, _source) do
      send(self(), :transformed)
      File.cp!(source, dest)
      {:ok, %{}}
    end
  end

  alias __MODULE__.{
    KeyAlsoPost,
    Keyed,
    KeyedPost,
    KeyOnlyPost,
    PolyPost,
    Tenanted,
    TenantPost,
    TwoOwnerPage,
    TwoOwnerPost
  }

  # The blob events received so far, up to the blob's create; the rest are
  # dropped
  defp blob_events_before_create(events \\ []) do
    receive do
      {:blob, :create, :create_blob} ->
        flush_blob_events()
        Enum.reverse(events)

      {:blob, type, action} ->
        blob_events_before_create([{type, action} | events])
    after
      0 -> flunk("the blob was not created")
    end
  end

  defp flush_blob_events do
    receive do
      {:blob, _, _} -> flush_blob_events()
    after
      0 -> :ok
    end
  end

  defp attach!(record, name, content, opts \\ []) do
    {:ok, result} = Operations.attach(record, name, content, [filename: "f.txt"] ++ opts)
    result
  end

  describe "a has_one_attached" do
    for {host, owner_key} <- [
          {KeyedPost, :post_id},
          {PolyPost, nil},
          {TwoOwnerPost, :post_id},
          {TwoOwnerPage, :page_id}
        ] do
      @host host
      @owner_key owner_key

      test "takes one attachment row per record and name (#{inspect(host)})" do
        post = Ash.create!(@host, %{})
        %{attachment: first, blob: blob} = attach!(post, :cover, "one")

        params =
          first
          |> Map.take([:name, :single, :blob_id, :record_type, :record_id, @owner_key])
          |> Map.reject(fn {key, value} -> is_nil(key) or is_nil(value) end)

        assert params.single == true

        assert {:error, error} =
                 Rows.create_attachment(first.__struct__, %{params | blob_id: blob.id}, [])

        assert Exception.message(error) =~ "already has a file attached under this name"
      end

      test "a has_many takes several rows, without single (#{inspect(host)})" do
        post = Ash.create!(@host, %{})
        %{attachment: one} = attach!(post, :docs, "one")
        %{attachment: two} = attach!(post, :docs, "two")

        assert one.single == nil
        assert two.single == nil
        assert length(Ash.load!(post, :docs).docs) == 2
      end
    end
  end

  describe "a blob's key" do
    test "names one file on a service" do
      attrs = %{key: "taken/one", filename: "f", service_name: "test"}

      assert {:ok, _} = Rows.create_blob(Keyed.Blob, attrs, :stored, [])

      assert {:error, %AshStorage.Error.Invalid{reason: :taken, key: "taken/one"}} =
               Rows.create_blob(Keyed.Blob, attrs, :stored, [])
    end

    test "may be used by another service" do
      attrs = %{key: "taken/two", filename: "f", service_name: "test"}

      assert {:ok, _} = Rows.create_blob(Keyed.Blob, attrs, :stored, [])

      assert {:ok, _} =
               Rows.create_blob(
                 Keyed.Blob,
                 %{attrs | service_name: "elsewhere"},
                 :stored,
                 []
               )
    end

    test "from a fixed path is compared with the extension it was given" do
      post = Ash.create!(KeyedPost, %{})
      png = [filename: "a.png", content_type: "image/png"]
      assert {:ok, %{blob: blob}} = Operations.attach(post, :fixed, "one", png)
      assert blob.key == "fixed/one.png"

      assert {:error, error} = Operations.attach(Ash.create!(KeyedPost, %{}), :fixed, "two", png)
      assert Exception.message(error) =~ ~s[:taken (for key "fixed/one.png")]
    end

    test "from a fixed path is refused for a second file before anything is uploaded" do
      %{blob: first} = attach!(Ash.create!(KeyedPost, %{}), :fixed, "first")
      assert first.key == "fixed/one"
      keys = Store.list_keys()

      assert {:error, error} =
               Operations.attach(Ash.create!(KeyedPost, %{}), :fixed, "second", filename: "f")

      assert Exception.message(error) =~ ~s[:taken (for key "fixed/one")]
      assert Store.list_keys() == keys
      assert {:ok, "first"} = Store.download("fixed/one", [])
    end

    test "from a fixed path is found by the lookup even when the caller cannot read blobs" do
      opts = [filename: "f", actor: %{id: "caller"}, authorize?: true]

      assert {:ok, _} = Operations.attach(Ash.create!(HiddenPost, %{}), :fixed, "first", opts)

      assert {:error, error} =
               Operations.attach(Ash.create!(HiddenPost, %{}), :fixed, "second", opts)

      assert Exception.message(error) =~ ~s[:taken (for key "fixed/hidden")]
      assert {:ok, "first"} = Store.download("fixed/hidden", [])
    end

    test "from a fixed path is looked up on its own service only" do
      %{blob: first} = attach!(Ash.create!(KeyedPost, %{}), :fixed, "first")

      assert {:ok, %{blob: other}} =
               Operations.attach(Ash.create!(KeyedPost, %{}), :fixed_elsewhere, "other",
                 filename: "f"
               )

      assert other.key == first.key
      assert other.service_name != first.service_name
    end

    test "from a fixed path is refused by prepare_direct_upload/3" do
      attach!(Ash.create!(KeyedPost, %{}), :fixed, "first")

      assert {:error, %AshStorage.Error.Invalid{reason: :taken, key: "fixed/one"}} =
               Operations.prepare_direct_upload(KeyedPost, :fixed, filename: "f", byte_size: 5)
    end

    # The blob is read again after its create (the lock taken before it is
    # linked), so the reads that count are the ones before the create
    test "that is generated is not looked up before the upload" do
      domain = Ash.Domain.Info.short_name(AshStorage.Test.OpenDomain)
      handler = "identities-test-#{System.unique_integer()}"
      parent = self()

      :telemetry.attach_many(
        handler,
        [[:ash, domain, :read, :start], [:ash, domain, :create, :start]],
        fn [:ash, _domain, type, :start], _measurements, metadata, _ ->
          if metadata.resource == Keyed.Blob, do: send(parent, {:blob, type, metadata.action})
        end,
        nil
      )

      try do
        attach!(Ash.create!(KeyedPost, %{}), :cover, "x")
        refute {:read, :read_blobs} in blob_events_before_create()

        attach!(Ash.create!(KeyedPost, %{}), :fixed, "x")
        assert {:read, :read_blobs} in blob_events_before_create()
      after
        :telemetry.detach(handler)
      end
    end
  end

  describe "a blob resource with an identity on key alone" do
    for host <- [KeyOnlyPost, KeyAlsoPost] do
      @host host

      test "refuses a key another service uses, as taken (#{inspect(host)})" do
        attach!(Ash.create!(@host, %{}), :fixed, "first")

        assert {:error, error} =
                 Operations.attach(Ash.create!(@host, %{}), :fixed_elsewhere, "other",
                   filename: "f"
                 )

        assert Exception.message(error) =~ ~s[:taken (for key "fixed/one")]

        assert {:error, %AshStorage.Error.Invalid{reason: :taken, key: "fixed/one"}} =
                 Operations.prepare_direct_upload(@host, :fixed_elsewhere,
                   filename: "f",
                   byte_size: 5
                 )
      end
    end
  end

  describe "under attribute multitenancy" do
    test "the same key is accepted in two tenants, and refused twice in one" do
      attrs = %{key: "tenant/one", filename: "f", service_name: "test"}
      [a, b] = [Ash.UUID.generate(), Ash.UUID.generate()]

      assert {:ok, _} = Rows.create_blob(Tenanted.Blob, attrs, :stored, tenant: a)
      assert {:ok, _} = Rows.create_blob(Tenanted.Blob, attrs, :stored, tenant: b)

      assert {:error, %AshStorage.Error.Invalid{reason: :taken, key: "tenant/one"}} =
               Rows.create_blob(Tenanted.Blob, attrs, :stored, tenant: a)
    end

    # The key is unique within a tenant, while the service's keys are shared
    # by all of them: a fixed key that leaves the tenant out is accepted in a
    # second tenant, whose upload overwrites the first tenant's file, and
    # whose purge deletes it. This pins that known behaviour.
    test "the lookup for a fixed key runs in the tenant, and the file is shared" do
      [a, b] = [Ash.UUID.generate(), Ash.UUID.generate()]

      [{post_a, blob_a}, {post_b, blob_b}] =
        for {tenant, content} <- [{a, "tenant a"}, {b, "tenant b"}] do
          post = Ash.create!(TenantPost, %{org_id: tenant}, tenant: tenant)

          assert {:ok, %{blob: blob}} =
                   Operations.attach(post, :fixed, content, filename: "f", tenant: tenant)

          {post, blob}
        end

      assert blob_a.key == blob_b.key
      assert {:ok, "tenant b"} = Store.download("fixed/one", [])

      assert {:ok, [_]} = Operations.purge(post_b, :fixed, tenant: b)
      refute Store.exists?("fixed/one")
      assert Ash.load!(post_a, [fixed: :blob], tenant: a).fixed.blob.id == blob_a.id
    end
  end

  describe "a variant" do
    test "generated a second time runs no transform and no upload" do
      %{blob: source} =
        attach!(Ash.create!(KeyedPost, %{}), :docs, "x", content_type: "text/plain")

      {:ok, target} = AshStorage.Pipeline.resolve(KeyedPost, :docs)

      variant_def = %AshStorage.VariantDefinition{
        name: :counted,
        module: AshStorage.IdentitiesTest.CountingVariant,
        generate: :on_demand
      }

      assert {:ok, one} =
               AshStorage.VariantGenerator.generate(
                 source,
                 variant_def,
                 target,
                 %Scope{},
                 :request
               )

      assert_received :transformed
      uploads = Store.list_keys()

      assert {:ok, %{id: id}} =
               AshStorage.VariantGenerator.generate(
                 source,
                 variant_def,
                 target,
                 %Scope{},
                 :request
               )

      assert id == one.id
      refute_received :transformed
      assert Store.list_keys() == uploads
    end

    test "generated twice is one row and one file" do
      %{blob: source} =
        attach!(Ash.create!(KeyedPost, %{}), :cover, "x", content_type: "text/plain")

      # without the row the attach made
      for row <- Ash.load!(source, :all_variants, authorize?: false).all_variants,
          do: Ash.destroy!(row, action: :destroy_blob, authorize?: false)

      {:ok, target} = AshStorage.Pipeline.resolve(KeyedPost, :cover)
      [variant_def] = target.attachment.variants

      assert {:ok, one} =
               AshStorage.VariantGenerator.generate(
                 source,
                 variant_def,
                 target,
                 %Scope{},
                 :request
               )

      keys = Store.list_keys()

      assert {:ok, two} =
               AshStorage.VariantGenerator.generate(
                 source,
                 variant_def,
                 target,
                 %Scope{},
                 :request
               )

      assert two.id == one.id
      assert Store.list_keys() == keys
      assert [_] = Ash.load!(source, :variants).variants
    end

    test "inserted twice is refused by the identity" do
      %{blob: source} =
        attach!(Ash.create!(KeyedPost, %{}), :cover, "x", content_type: "text/plain")

      attrs = %{
        filename: "v",
        service_name: "test",
        variant_of_blob_id: source.id,
        variant_name: "upper",
        variant_digest: "d"
      }

      assert {:ok, _} = Rows.create_variant(Keyed.Blob, Map.put(attrs, :key, "v/1"), [])
      assert {:error, error} = Rows.create_variant(Keyed.Blob, Map.put(attrs, :key, "v/2"), [])
      assert Exception.message(error) =~ "has already been taken"
    end
  end
end
