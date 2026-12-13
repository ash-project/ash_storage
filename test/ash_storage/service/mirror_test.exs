defmodule AshStorage.Service.MirrorTest do
  # Changes the application's configuration
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias AshStorage.Error.{Denied, NotFound, Unavailable}
  alias AshStorage.Service.Context
  alias AshStorage.Service.Mirror
  alias AshStorage.Service.Test, as: TestService

  @primary_table :"#{__MODULE__}.Primary"
  @secondary_table :"#{__MODULE__}.Secondary"

  defmodule PrimaryWithAttrs do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def upload(_, _, _), do: {:ok, %{encryption_key: "primary-key"}}
  end

  defmodule FailingUpload do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def upload(key, _, _),
      do: {:error, %AshStorage.Error.Unavailable{operation: :upload, key: key, reason: 503}}
  end

  defmodule ErroringDownload do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def download(key, _),
      do:
        {:error, %AshStorage.Error.Unavailable{operation: :download, key: key, reason: :timeout}}
  end

  defmodule FailingDelete do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def delete(key, _),
      do: {:error, %AshStorage.Error.Denied{operation: :delete, key: key, reason: 403}}
  end

  defmodule UnavailableDelete do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def delete(key, _),
      do: {:error, %AshStorage.Error.Unavailable{operation: :delete, key: key, reason: 503}}
  end

  # The options of a tenant's child
  def tenant_child(tenant), do: [name: :"#{__MODULE__}.#{tenant}"]

  defmodule Blob do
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
      service :primary,
              {AshStorage.Service.Test,
               name: :"Elixir.AshStorage.Service.MirrorTest.Primary",
               base_url: "http://primary.test"}

      service :secondary,
              {AshStorage.Service.Test,
               name: :"Elixir.AshStorage.Service.MirrorTest.Secondary",
               base_url: "http://secondary.test"}

      service :with_attrs, {AshStorage.Service.MirrorTest.PrimaryWithAttrs, []}
      service :failing_upload, {AshStorage.Service.MirrorTest.FailingUpload, []}
      service :erroring_download, {AshStorage.Service.MirrorTest.ErroringDownload, []}
      service :failing_delete, {AshStorage.Service.MirrorTest.FailingDelete, []}
      service :unavailable_delete, {AshStorage.Service.MirrorTest.UnavailableDelete, []}

      service :per_tenant,
              {AshStorage.Service.Test,
               tenant_opts: &AshStorage.Service.MirrorTest.tenant_child/1}

      service :mirror, {AshStorage.Service.Mirror, primary: :primary, mirrors: [:secondary]}

      service :attrs_mirror,
              {AshStorage.Service.Mirror, primary: :with_attrs, mirrors: [:secondary]}

      service :failing_mirror,
              {AshStorage.Service.Mirror, primary: :primary, mirrors: [:failing_upload]}

      service :erroring_mirror,
              {AshStorage.Service.Mirror, primary: :erroring_download, mirrors: [:secondary]}

      service :delete_mirror,
              {AshStorage.Service.Mirror, primary: :failing_delete, mirrors: [:secondary]}

      service :two_failing_mirror,
              {AshStorage.Service.Mirror,
               primary: :unavailable_delete, mirrors: [:secondary, :failing_delete]}

      service :tenant_mirror,
              {AshStorage.Service.Mirror, primary: :per_tenant, mirrors: [:secondary]}

      service :configured
    end

    attributes do
      uuid_primary_key :id
    end
  end

  setup do
    for table <- [@primary_table, @secondary_table] do
      TestService.start(name: table)
      TestService.reset!(name: table)
    end

    on_exit(fn -> Application.delete_env(:ash_storage, Blob) end)
  end

  # The context the library gives the Mirror declared as `name`
  defp ctx(name, extras \\ []) do
    {Mirror, opts} = AshStorage.Services.fetch!(Blob, name, tenant: extras[:tenant])
    Context.new(opts, [service: name, blob_resource: Blob] ++ extras)
  end

  defp stored?(table, key), do: TestService.exists?(key, name: table)
  defp put(table, key, data), do: :ok = TestService.upload(key, data, Context.new(name: table))

  describe "upload/3" do
    test "writes to every child" do
      assert :ok == Mirror.upload("file.txt", "hello", ctx(:mirror))

      assert stored?(@primary_table, "file.txt")
      assert stored?(@secondary_table, "file.txt")
    end

    test "returns what the primary returns beyond :ok" do
      assert {:ok, %{encryption_key: "primary-key"}} ==
               Mirror.upload("file.txt", "hi", ctx(:attrs_mirror))
    end

    test "stops at a child's error and returns it" do
      assert {:error, %Unavailable{reason: 503}} =
               Mirror.upload("file.txt", "hi", ctx(:failing_mirror))

      assert stored?(@primary_table, "file.txt")
    end
  end

  describe "reads" do
    test "come from the primary when it has the file" do
      put(@primary_table, "file.txt", "primary-bytes")
      put(@secondary_table, "file.txt", "secondary-bytes")

      assert {:ok, "primary-bytes"} = Mirror.download("file.txt", ctx(:mirror))
    end

    test "fall through to the mirror at NotFound" do
      put(@secondary_table, "file.txt", "secondary-bytes")

      assert {:ok, "secondary-bytes"} = Mirror.download("file.txt", ctx(:mirror))
      assert {:ok, stream} = Mirror.stream_download("file.txt", ctx(:mirror))
      assert Enum.join(stream) == "secondary-bytes"
      assert {:ok, %{byte_size: 15}} = Mirror.head("file.txt", ctx(:mirror))
      assert {:ok, true} == Mirror.exists?("file.txt", ctx(:mirror))
    end

    test "are NotFound when no child has the file" do
      assert {:error, %NotFound{operation: :download, key: "missing.txt", service: :mirror}} =
               Mirror.download("missing.txt", ctx(:mirror))

      assert {:error, %NotFound{operation: :head}} = Mirror.head("missing.txt", ctx(:mirror))
      assert {:ok, false} == Mirror.exists?("missing.txt", ctx(:mirror))
    end

    test "return an error other than NotFound as it is" do
      put(@secondary_table, "file.txt", "secondary-bytes")

      assert {:error, %Unavailable{reason: :timeout}} =
               Mirror.download("file.txt", ctx(:erroring_mirror))
    end

    test "pass the context on, with the child's name and options" do
      Mirror.upload("file.txt", "hello", ctx(:mirror))
      bad = Context.put_expected_md5(ctx(:mirror), Base.encode64(:erlang.md5("not-hello")))

      assert {:error, %AshStorage.Error.ChecksumMismatch{service: :primary}} =
               Mirror.download("file.txt", bad)

      good = Context.put_expected_md5(ctx(:mirror), Base.encode64(:erlang.md5("hello")))
      assert {:ok, "hello"} = Mirror.download("file.txt", good)
    end
  end

  describe "delete/2" do
    test "deletes from every child" do
      Mirror.upload("file.txt", "data", ctx(:mirror))
      assert :ok == Mirror.delete("file.txt", ctx(:mirror))

      refute stored?(@primary_table, "file.txt")
      refute stored?(@secondary_table, "file.txt")
    end

    test "goes on past a failing child and returns its error" do
      put(@secondary_table, "file.txt", "data")

      assert {:error, %Denied{reason: 403}} = Mirror.delete("file.txt", ctx(:delete_mirror))
      refute stored?(@secondary_table, "file.txt")
    end

    test "returns the first error when several children fail" do
      put(@secondary_table, "file.txt", "data")

      assert {:error, %Unavailable{reason: 503}} =
               Mirror.delete("file.txt", ctx(:two_failing_mirror))

      refute stored?(@secondary_table, "file.txt")
    end
  end

  describe "url/2 and direct_upload/2" do
    test "url/2 only consults the primary" do
      assert "http://primary.test/photo.jpg" == Mirror.url("photo.jpg", ctx(:mirror))
    end

    test "direct_upload/2 only consults the primary" do
      assert {:ok, %{url: url, method: :put}} = Mirror.direct_upload("photo.jpg", ctx(:mirror))
      assert url == "http://primary.test/direct/photo.jpg"
    end
  end

  test "a child with :tenant_opts gets the Mirror's tenant" do
    tenant = "acme"
    table = :"#{__MODULE__}.#{tenant}"
    TestService.start(name: table)
    TestService.reset!(name: table)

    assert :ok == Mirror.upload("file.txt", "hello", ctx(:tenant_mirror, tenant: tenant))
    assert stored?(table, "file.txt")
    assert stored?(@secondary_table, "file.txt")
  end

  test "a child with :tenant_opts gets the blob's tenant when the call gives none" do
    tenant = "from-blob"
    table = :"#{__MODULE__}.#{tenant}"
    TestService.start(name: table)
    TestService.reset!(name: table)

    blob = Ash.Resource.put_metadata(struct(Blob), :tenant, tenant)

    assert :ok == Mirror.upload("file.txt", "hello", ctx(:tenant_mirror, blob: blob))
    assert stored?(table, "file.txt")
  end

  describe "a child that resolves to a Mirror when the Mirror is used" do
    for {title, children, child} <- [
          {"the Mirror itself", [primary: :primary, mirrors: [:configured]], "configured"},
          {"another Mirror", [primary: :mirror], "mirror"}
        ] do
      test "fails every call, before any child is called: #{title}" do
        Application.put_env(:ash_storage, Blob,
          services: [configured: {Mirror, unquote(children)}]
        )

        ctx = ctx(:configured)
        reason = {:mirror_as_child, unquote(child)}

        assert {:error, %AshStorage.Error.Invalid{operation: :upload, reason: ^reason}} =
                 Mirror.upload("file.txt", "hello", ctx)

        refute stored?(@primary_table, "file.txt")

        assert {:error, %AshStorage.Error.Invalid{operation: :delete, reason: ^reason}} =
                 Mirror.delete("file.txt", ctx)

        assert {:error,
                %AshStorage.Error.Invalid{
                  operation: :download,
                  reason: ^reason,
                  service: :configured
                }} = Mirror.download("file.txt", ctx)
      end
    end
  end

  test "AshStorage.Services.child/2 without a blob resource is UnknownService" do
    assert {:error, %AshStorage.Error.UnknownService{name: :primary, reason: :not_declared}} =
             AshStorage.Services.child(Context.new([]), :primary)
  end

  test "a child the blob resource cannot resolve is its error" do
    Application.put_env(:ash_storage, Blob,
      services: [configured: {Mirror, primary: :primary, mirrors: [:configured_child]}]
    )

    assert {:error, %AshStorage.Error.UnknownService{name: :configured_child}} =
             Mirror.download("file.txt", ctx(:configured))
  end

  describe "refused" do
    defp compile(name, services) do
      module = Module.concat(__MODULE__, name)

      output =
        capture_io(:stderr, fn ->
          Code.compile_string("""
          defmodule #{inspect(module)} do
            use Ash.Resource,
              otp_app: :ash_storage,
              domain: AshStorage.Test.OpenDomain,
              data_layer: Ash.DataLayer.Ets,
              extensions: [AshStorage.BlobResource]

            ets do
              private? true
            end

            services do
              service :one, {AshStorage.Service.Test, []}
              service :inner, {AshStorage.Service.Mirror, primary: :one}
              service :configured
              #{services}
            end

            attributes do
              uuid_primary_key :id
            end
          end
          """)
        end)

      {module, output}
    end

    defp verify(module),
      do: AshStorage.BlobResource.Verifiers.ValidateServices.verify(module.spark_dsl_config())

    for {title, name, services, message} <- [
          {"a child that is not declared", Undeclared,
           "service :m, {AshStorage.Service.Mirror, primary: :one, mirrors: [:nope]}",
           "names :nope, which the blob resource does not declare"},
          {"the Mirror itself", Itself,
           "service :m, {AshStorage.Service.Mirror, primary: :one, mirrors: [:m]}",
           "the Mirror :m names itself"},
          {"a Mirror as a child", Nested,
           "service :m, {AshStorage.Service.Mirror, primary: :one, mirrors: [:inner]}",
           "names :inner, which is a Mirror"},
          {"children given as tuples", Tuples,
           "service :m, {AshStorage.Service.Mirror, services: [{AshStorage.Service.Test, []}]}",
           "lists its children under `:services`"},
          {"a child named twice", Twice,
           "service :m, {AshStorage.Service.Mirror, primary: :one, mirrors: [:one]}",
           "the Mirror :m names :one more than once"},
          {"`:mirrors` on a service that is not a Mirror", StrayMirrors,
           "service :m, {AshStorage.Service.Test, mirrors: [{AshStorage.Service.Test, []}]}",
           ":m is defined with `:mirrors`, which AshStorage.Service.Test does not read"},
          {"`:services` on a service that is not a Mirror", StrayServices,
           "service :m, {AshStorage.Service.Test, services: [{AshStorage.Service.Test, []}]}",
           ":m is defined with `:services`, which AshStorage.Service.Test does not read"}
        ] do
      test "in the services section: #{title}" do
        {module, output} = compile(unquote(name), unquote(services))

        assert {:error, %Spark.Error.DslError{path: [:services], message: message}} =
                 verify(module)

        assert message =~ unquote(message)
        assert output =~ unquote(message)
      end
    end

    test "by validate!/1, in the configuration" do
      {module, _output} = compile(Configured, "")
      on_exit(fn -> Application.delete_env(:ash_storage, module) end)

      for {children, message} <- [
            {[primary: :one, mirrors: [:nope]], "names :nope, which the blob resource does not"},
            {[primary: :configured], "the Mirror :configured names itself"},
            {[primary: :inner], "names :inner, which is a Mirror"},
            {[primary: :one, mirrors: [:one]], "names :one more than once"},
            {[mirrors: [:one]], "the Mirror :configured needs `primary:` with the name"},
            {[primary: :one, mirrors: :one], "and `mirrors:` with a list of names"}
          ] do
        Application.put_env(:ash_storage, module, services: [configured: {Mirror, children}])

        error = assert_raise ArgumentError, fn -> AshStorage.Services.validate!(module) end
        assert error.message =~ message
      end

      for key <- [:mirrors, :services] do
        Application.put_env(:ash_storage, module,
          services: [configured: {AshStorage.Service.Test, [{key, [:one]}]}]
        )

        error = assert_raise ArgumentError, fn -> AshStorage.Services.validate!(module) end

        assert error.message =~
                 ":configured is defined with `#{inspect(key)}`, which AshStorage.Service.Test"
      end

      Application.put_env(:ash_storage, module, services: [configured: {Mirror, primary: :one}])
      assert :ok = AshStorage.Services.validate!(module)
    end
  end
end
