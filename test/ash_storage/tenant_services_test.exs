defmodule AshStorage.TenantServicesTest do
  # A service whose options come in part from the tenant, under both
  # multitenancy strategies, on every path that stores, reads or deletes a
  # file. Changes the application's configuration.
  use AshStorage.StorageCase, async: false

  import ExUnit.CaptureIO
  import AshStorage.Test.Helpers, only: [prepared_blob!: 3, signed_id: 4]

  alias AshStorage.Error.Invalid
  alias AshStorage.Operations
  alias AshStorage.Service.Disk

  # The Disk options of a tenant: a root and URLs for that tenant alone
  def disk_opts(tenant) do
    [
      root: Path.join([System.tmp_dir!(), "ash_storage_tenant_services", tenant]),
      base_url: "/files/#{tenant}"
    ]
  end

  def recorded_opts(tenant), do: [bucket: "bucket-#{tenant}"]

  def not_a_keyword_list(_tenant), do: :none

  def two_arguments(_tenant, _other), do: []

  # The test service, telling the test process the options of each call
  defmodule Recording do
    @moduledoc false
    use AshStorage.Test.DelegatingService

    @impl true
    def direct_upload(key, ctx, request) do
      send(self(), {:called, :direct_upload, ctx.service_opts})
      AshStorage.Service.Test.direct_upload(key, ctx, request)
    end

    @impl true
    def head(key, ctx) do
      send(self(), {:called, :head, ctx.service_opts})
      AshStorage.Service.Test.head(key, ctx)
    end
  end

  defmodule ContextStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      multitenancy: :context,
      host: AshStorage.TenantServicesTest.ContextPost,
      services: [
        disk: {AshStorage.Service.Disk, tenant_opts: &AshStorage.TenantServicesTest.disk_opts/1},
        recording:
          {AshStorage.TenantServicesTest.Recording,
           tenant_opts: {AshStorage.TenantServicesTest, :recorded_opts, []}},
        no_keywords:
          {AshStorage.Service.Test,
           tenant_opts: {AshStorage.TenantServicesTest, :not_a_keyword_list, []}}
      ]
  end

  defmodule AttributeStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      multitenancy: :attribute,
      host: AshStorage.TenantServicesTest.AttributePost,
      services: [
        disk:
          {AshStorage.Service.Disk, tenant_opts: {AshStorage.TenantServicesTest, :disk_opts, []}},
        recording:
          {AshStorage.TenantServicesTest.Recording,
           tenant_opts: &AshStorage.TenantServicesTest.recorded_opts/1},
        no_keywords:
          {AshStorage.Service.Test,
           tenant_opts: &AshStorage.TenantServicesTest.not_a_keyword_list/1}
      ]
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

    multitenancy do
      strategy :context
    end

    storage do
      service(:disk)
      blob_resource(AshStorage.TenantServicesTest.ContextStorage.Blob)
      attachment_resource(AshStorage.TenantServicesTest.ContextStorage.Attachment)

      has_one_attached :cover do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end

      has_one_attached(:upload, service: :recording)
      has_one_attached(:broken, service: :no_keywords)
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]

      update :set_upload_blob do
        require_atomic? false
        argument :upload_blob_id, :string, allow_nil?: true

        change attach_blob(:upload, argument: :upload_blob_id)
      end
    end
  end

  defmodule AttributePost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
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
      service(:disk)
      blob_resource(AshStorage.TenantServicesTest.AttributeStorage.Blob)
      attachment_resource(AshStorage.TenantServicesTest.AttributeStorage.Attachment)

      has_one_attached :cover do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end

      has_one_attached(:upload, service: :recording)
      has_one_attached(:broken, service: :no_keywords)
    end

    attributes do
      uuid_primary_key :id
      attribute :org_id, :uuid, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: []]

      update :set_upload_blob do
        require_atomic? false
        argument :upload_blob_id, :string, allow_nil?: true

        change attach_blob(:upload, argument: :upload_blob_id)
      end
    end
  end

  setup do
    File.rm_rf!(Path.join(System.tmp_dir!(), "ash_storage_tenant_services"))
    on_exit(fn -> File.rm_rf!(Path.join(System.tmp_dir!(), "ash_storage_tenant_services")) end)
  end

  defp in_root?(tenant, key), do: File.exists?(Path.join(disk_opts(tenant)[:root], key))

  defp attach!(post, tenant, content \\ "cover") do
    {:ok, %{blob: blob, record: post}} =
      Operations.attach(post, :cover, content,
        filename: "c.txt",
        content_type: "text/plain",
        tenant: tenant
      )

    {post, blob}
  end

  defp reread(blob, tenant),
    do: Ash.get!(blob.__struct__, blob.id, action: :read_blobs, authorize?: false, tenant: tenant)

  for {strategy, post, blob} <- [
        {:context, ContextPost, ContextStorage.Blob},
        {:attribute, AttributePost, AttributeStorage.Blob}
      ] do
    describe "under #{strategy} multitenancy" do
      @post post
      @blob blob

      setup do
        %{tenant: Ash.UUID.generate(), other: Ash.UUID.generate()}
      end

      test "two tenants' files land in two roots", %{tenant: tenant, other: other} do
        {_post, ours} = attach!(Ash.create!(@post, %{}, tenant: tenant), tenant, "ours")
        {_post, theirs} = attach!(Ash.create!(@post, %{}, tenant: other), other, "theirs")

        assert in_root?(tenant, ours.key)
        refute in_root?(other, ours.key)
        assert in_root?(other, theirs.key)
        refute in_root?(tenant, theirs.key)
      end

      test "a struct tenant reaches the function as its stored form", %{tenant: id} do
        tenant = %AshStorage.Test.Tenant{id: id}
        {_post, blob} = attach!(Ash.create!(@post, %{}, tenant: tenant), tenant)

        assert in_root?(id, blob.key)
      end

      test "the URL and a variant's URL use the tenant's root", %{tenant: tenant} do
        {post, blob} = attach!(Ash.create!(@post, %{}, tenant: tenant), tenant)

        post = Ash.load!(post, [:cover_url, :cover_upper_url], tenant: tenant)
        assert URI.parse(post.cover_url).path == "/files/#{tenant}/#{blob.key}"

        prefix = "/files/#{tenant}/"
        assert ^prefix <> variant_key = URI.parse(post.cover_upper_url).path
        assert in_root?(tenant, variant_key)
      end

      test "ensure_variant/4 generates a variant into the tenant's root", %{
        tenant: tenant,
        other: other
      } do
        {post, blob} = attach!(Ash.create!(@post, %{}, tenant: tenant), tenant)

        # the variant the attach made goes, as for a file attached before the
        # variant was declared
        made = Ash.load!(reread(blob, tenant), :variants, authorize?: false, tenant: tenant)
        [eager] = made.variants
        Ash.destroy!(eager, action: :destroy_blob, authorize?: false, tenant: tenant)

        assert {:ok, variant} = Operations.ensure_variant(post, :cover, :upper, tenant: tenant)
        refute variant.id == eager.id
        assert in_root?(tenant, variant.key)
        refute in_root?(other, variant.key)
      end

      test "download/2 takes the call's tenant, else the blob's", %{tenant: tenant} do
        {_post, blob} = attach!(Ash.create!(@post, %{}, tenant: tenant), tenant)

        assert {:ok, "cover"} = Operations.download(blob, tenant: tenant)
        # the blob attach/4 returns, and one read in the tenant, carry it
        assert {:ok, "cover"} = Operations.download(blob)
        assert {:ok, "cover"} = Operations.download(reread(blob, tenant))
      end

      test "an inline purge deletes from the tenant's root", %{tenant: tenant} do
        {post, blob} = attach!(Ash.create!(@post, %{}, tenant: tenant), tenant)

        assert {:ok, _} = Operations.purge(post, :cover, tenant: tenant)
        refute in_root?(tenant, blob.key)
      end

      test "a dependent destroy deletes from the tenant's root", %{tenant: tenant} do
        {post, blob} = attach!(Ash.create!(@post, %{}, tenant: tenant), tenant)

        Ash.destroy!(post, tenant: tenant)
        refute in_root?(tenant, blob.key)
      end

      test "purge_marked/2 deletes from the tenant's root", %{tenant: tenant} do
        {post, blob} = attach!(Ash.create!(@post, %{}, tenant: tenant), tenant)
        {:ok, _} = Operations.detach(post, :cover, tenant: tenant)
        Ash.Seed.update!(reread(blob, tenant), %{state: :purging}, tenant: tenant)

        assert {:ok, %{purged: 1, errors: []}} = Operations.purge_marked(@blob, tenant: tenant)
        refute in_root?(tenant, blob.key)
      end

      test "sweep/2 deletes from the tenant's root", %{tenant: tenant} do
        {post, blob} = attach!(Ash.create!(@post, %{}, tenant: tenant), tenant)
        {:ok, _} = Operations.detach(post, :cover, tenant: tenant)
        past = DateTime.add(DateTime.utc_now(), -3, :day)
        Ash.Seed.update!(reread(blob, tenant), %{updated_at: past}, tenant: tenant)

        assert {:ok, %{purged: 1, errors: []}} = Operations.sweep(@blob, tenant: tenant)
        refute in_root?(tenant, blob.key)
      end

      test "a direct upload is prepared and confirmed with the tenant's options",
           %{tenant: tenant} do
        {:ok, upload} =
          Operations.prepare_direct_upload(@post, :upload,
            filename: "u.txt",
            content_type: "text/plain",
            byte_size: 3,
            tenant: tenant
          )

        assert_received {:called, :direct_upload, opts}
        assert opts == [bucket: "bucket-#{tenant}"]

        blob = prepared_blob!(upload, @blob, tenant: tenant)
        :ok = AshStorage.Service.Test.put_direct(upload, "abc")

        @post
        |> Ash.create!(%{}, tenant: tenant)
        |> Ash.Changeset.for_update(
          :set_upload_blob,
          %{upload_blob_id: signed_id(blob, @post, :upload, tenant: tenant)},
          tenant: tenant
        )
        |> Ash.update!()

        assert_received {:called, :head, ^opts}
      end

      test "the call's tenant comes before the blob's", %{tenant: tenant, other: other} do
        {_post, blob} = attach!(Ash.create!(@post, %{}, tenant: tenant), tenant)

        # the blob carries its tenant; the call names another, whose root
        # holds no such file
        assert {:error, %AshStorage.Error.NotFound{}} =
                 Operations.download(reread(blob, tenant), tenant: other)
      end

      test "a service that cannot be resolved fails the URL and the variant's URL",
           %{tenant: tenant} do
        {post, blob} = attach!(Ash.create!(@post, %{}, tenant: tenant), tenant)
        Ash.Seed.update!(reread(blob, tenant), %{service_name: "no_keywords"}, tenant: tenant)

        assert {:error, error} = Ash.load(post, :cover_url, tenant: tenant)
        assert Exception.message(error) =~ "tenant_opts"

        # the variant has to be generated, from a source whose service the
        # tenant's function cannot give
        assert {:error, error} = Ash.load(post, :cover_upper_url, tenant: tenant)
        assert Exception.message(error) =~ "tenant_opts"
      end

      test "a function that returns no keyword list is an error", %{tenant: tenant} do
        post = Ash.create!(@post, %{}, tenant: tenant)

        assert {:error, error} =
                 Operations.attach(post, :broken, "x", filename: "x.txt", tenant: tenant)

        assert Exception.message(error) =~ "tenant_opts"
      end
    end
  end

  describe "a blob without a tenant" do
    test "under attribute multitenancy takes the tenant from its attribute" do
      tenant = Ash.UUID.generate()
      post = Ash.create!(AttributePost, %{}, tenant: tenant)

      {:ok, %{blob: blob}} =
        Operations.attach(post, :cover, "cover", filename: "c.txt", tenant: tenant)

      blob = %{blob | __metadata__: %{}}
      assert {:ok, "cover"} = Operations.download(blob)
    end

    test "under context multitenancy is :tenant_required, and the function is not called" do
      tenant = Ash.UUID.generate()
      post = Ash.create!(ContextPost, %{}, tenant: tenant)

      {:ok, %{blob: blob}} =
        Operations.attach(post, :cover, "cover", filename: "c.txt", tenant: tenant)

      blob = %{blob | __metadata__: %{}}

      assert {:error, %Invalid{reason: :tenant_required, service: :disk}} =
               Operations.download(blob)
    end
  end

  # A blob resource with multitenancy whose service the configuration defines
  defmodule ConfiguredBlob do
    @moduledoc false
    use Ash.Resource,
      otp_app: :ash_storage,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage.BlobResource]

    ets do
      private? true
    end

    multitenancy do
      strategy :context
    end

    services do
      service :disk
    end

    attributes do
      uuid_primary_key :id
    end
  end

  # An anonymous function in the services section, which the resource
  # compiles into a named function
  defmodule AnonymousBlob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage.BlobResource]

    ets do
      private? true
    end

    multitenancy do
      strategy :context
    end

    services do
      service :disk,
              {AshStorage.Service.Disk,
               base_url: "/files", tenant_opts: fn tenant -> [root: "/roots/#{tenant}"] end}
    end

    attributes do
      uuid_primary_key :id
    end
  end

  test "an anonymous function in the services section is called with the stored tenant" do
    id = Ash.UUID.generate()
    tenant = %AshStorage.Test.Tenant{id: id}

    assert {:ok, {Disk, opts}} = AshStorage.Services.fetch(AnonymousBlob, :disk, tenant: tenant)
    assert opts == [base_url: "/files", root: "/roots/#{id}"]
    assert :ok = AshStorage.Services.validate!(AnonymousBlob)
  end

  defp configure!(services) do
    Application.put_env(:ash_storage, ConfiguredBlob, services: services)
    on_exit(fn -> Application.delete_env(:ash_storage, ConfiguredBlob) end)
  end

  describe "refused" do
    defp compile(source) do
      capture_io(:stderr, fn -> Code.compile_string(source) end)
    end

    defp blob_source(module, use_opts, services) do
      """
      defmodule #{inspect(module)} do
        use Ash.Resource,
          #{use_opts}
          domain: AshStorage.Test.OpenDomain,
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshStorage.BlobResource]

        ets do
          private? true
        end

        services do
          #{services}
        end

        attributes do
          uuid_primary_key :id
        end
      end
      """
    end

    test "on a blob resource without multitenancy, when compiling" do
      module = Module.concat(__MODULE__, NoTenancy)

      output =
        compile(
          blob_source(
            module,
            "",
            "service :disk, {AshStorage.Service.Disk, tenant_opts: &AshStorage.TenantServicesTest.disk_opts/1}"
          )
        )

      assert {:error, %Spark.Error.DslError{path: [:services], message: message}} =
               AshStorage.BlobResource.Verifiers.ValidateServices.verify(
                 module.spark_dsl_config()
               )

      assert message =~ "has no multitenancy, and :disk takes its options from the tenant"
      assert output =~ "has no multitenancy"
    end

    test "on a blob resource without multitenancy, by validate!/1 for the configuration" do
      module = Module.concat(__MODULE__, NoTenancyConfigured)
      compile(blob_source(module, "otp_app: :ash_storage,", "service :disk"))

      Application.put_env(:ash_storage, module,
        services: [disk: {Disk, tenant_opts: {__MODULE__, :disk_opts, []}}]
      )

      on_exit(fn -> Application.delete_env(:ash_storage, module) end)

      error = assert_raise ArgumentError, fn -> AshStorage.Services.validate!(module) end
      assert error.message =~ ":disk takes options from the tenant"
      assert error.message =~ "has no multitenancy"

      # and is :tenant_required when resolved
      assert {:error, %Invalid{reason: :tenant_required}} =
               AshStorage.Services.fetch(module, :disk, tenant: "acme")
    end

    test "an anonymous function in the configuration, by validate!/1 and when resolved" do
      configure!(disk: {Disk, tenant_opts: fn tenant -> [root: tenant] end})

      error = assert_raise ArgumentError, fn -> AshStorage.Services.validate!(ConfiguredBlob) end
      assert error.message =~ "is an anonymous function, which a release cannot write"
      assert error.message =~ "named capture"
      assert error.message =~ "{module, function, extra_args}"

      assert {:error, %Invalid{reason: :tenant_opts}} =
               AshStorage.Services.fetch(ConfiguredBlob, :disk, tenant: "acme")
    end

    test "a named capture of another arity, by validate!/1" do
      configure!(disk: {Disk, tenant_opts: &__MODULE__.two_arguments/2})

      error = assert_raise ArgumentError, fn -> AshStorage.Services.validate!(ConfiguredBlob) end
      assert error.message =~ "`:tenant_opts` is a function of arity 2; it takes the tenant only"
    end

    test "a function of another arity, or a value that is no function, in the services section" do
      for {value, problem} <- [
            {"fn tenant, _other -> [root: tenant] end", "is a function of arity 2"},
            {~s("/roots"), "is not a named capture of arity 1"}
          ] do
        module = Module.concat(__MODULE__, "DslForm#{System.unique_integer([:positive])}")

        source =
          blob_source(
            module,
            "",
            "service :disk, {AshStorage.Service.Disk, tenant_opts: #{value}}"
          )

        error = assert_raise Spark.Error.DslError, fn -> compile(source) end
        assert Exception.message(error) =~ problem
      end
    end

    test "a function that is not exported, by validate!/1" do
      configure!(disk: {Disk, tenant_opts: {__MODULE__, :no_such_function, []}})

      error = assert_raise ArgumentError, fn -> AshStorage.Services.validate!(ConfiguredBlob) end
      assert error.message =~ "the function of `:tenant_opts` is not exported"
    end

    test "nothing, by validate!/1, for a named capture or an MFA in the configuration" do
      configure!(disk: {Disk, tenant_opts: &__MODULE__.disk_opts/1})
      assert :ok = AshStorage.Services.validate!(ConfiguredBlob)

      configure!(disk: {Disk, tenant_opts: {__MODULE__, :disk_opts, []}})
      assert :ok = AshStorage.Services.validate!(ConfiguredBlob)
    end
  end

  test "the definition fetch/3 returns holds no :tenant_opts" do
    tenant = Ash.UUID.generate()

    assert {:ok, {Disk, opts}} =
             AshStorage.Services.fetch(AttributeStorage.Blob, :disk, tenant: tenant)

    assert opts == disk_opts(tenant)
    refute Keyword.has_key?(opts, :tenant_opts)
  end
end
