defmodule AshStorage.Service.MirrorTest do
  # Changes the application's configuration
  use ExUnit.Case, async: false

  import AshStorage.Test.Helpers, only: [source: 1, mismatched_source: 1, read: 3]

  import ExUnit.CaptureIO

  alias AshStorage.Error.{Denied, NotFound, Unavailable}
  alias AshStorage.Service.Context
  alias AshStorage.Service.Mirror
  alias AshStorage.Service.Test, as: TestService

  @primary_table :"#{__MODULE__}.Primary"
  @secondary_table :"#{__MODULE__}.Secondary"

  # Keeps the state `%{"kept_by" => name}`, and tells the test the state
  # each read and delete gets
  defmodule KeepsState do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def upload(_key, _source, ctx), do: {:ok, %{state: %{"kept_by" => "#{ctx.service}"}}}

    @impl true
    def stream(key, ctx, _opts) do
      send(self(), {:download, ctx.service, ctx.state})
      {:error, %AshStorage.Error.NotFound{operation: :stream, key: key}}
    end

    @impl true
    def delete(_key, ctx) do
      send(self(), {:delete, ctx.service, ctx.state})
      :ok
    end
  end

  defmodule FailingUpload do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def upload(key, _, _),
      do: {:error, %AshStorage.Error.Unavailable{operation: :upload, key: key, reason: 503}}
  end

  # Stores nothing and returns a bare `:ok`, which upload/3 may not
  defmodule BareOk do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def upload(_key, _source, _ctx), do: :ok
  end

  defmodule ErroringDownload do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def stream(key, _, _),
      do: {:error, %AshStorage.Error.Unavailable{operation: :stream, key: key, reason: :timeout}}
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

      service :keeps_a, {AshStorage.Service.MirrorTest.KeepsState, []}
      service :keeps_b, {AshStorage.Service.MirrorTest.KeepsState, []}
      service :failing_upload, {AshStorage.Service.MirrorTest.FailingUpload, []}
      service :bare_ok, {AshStorage.Service.MirrorTest.BareOk, []}
      service :erroring_download, {AshStorage.Service.MirrorTest.ErroringDownload, []}
      service :failing_delete, {AshStorage.Service.MirrorTest.FailingDelete, []}
      service :unavailable_delete, {AshStorage.Service.MirrorTest.UnavailableDelete, []}

      service :per_tenant,
              {AshStorage.Service.Test,
               tenant_opts: &AshStorage.Service.MirrorTest.tenant_child/1}

      service :mirror, {AshStorage.Service.Mirror, primary: :primary, mirrors: [:secondary]}

      service :state_mirror,
              {AshStorage.Service.Mirror, primary: :keeps_a, mirrors: [:secondary, :keeps_b]}

      service :mirror_state, {AshStorage.Service.Mirror, primary: :primary, mirrors: [:keeps_b]}

      service :failing_mirror,
              {AshStorage.Service.Mirror, primary: :primary, mirrors: [:failing_upload]}

      service :keeps_then_fails,
              {AshStorage.Service.Mirror,
               primary: :keeps_a, mirrors: [:secondary, :failing_upload, :keeps_b]}

      service :bare_mirror,
              {AshStorage.Service.Mirror, primary: :primary, mirrors: [:bare_ok]}

      service :a_then_b, {AshStorage.Service.Mirror, primary: :keeps_a, mirrors: [:keeps_b]}
      service :b_then_a, {AshStorage.Service.Mirror, primary: :keeps_b, mirrors: [:keeps_a]}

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

  defp put(table, key, data),
    do: {:ok, _} = TestService.upload(key, source(data), Context.new(name: table))

  describe "upload/3" do
    test "writes to every child" do
      assert {:ok, %{}} == Mirror.upload("file.txt", source("hello"), ctx(:mirror))

      assert stored?(@primary_table, "file.txt")
      assert stored?(@secondary_table, "file.txt")
    end

    test "keeps the children's states by name, a key only for a child that kept one" do
      assert {:ok,
              %{
                state: %{
                  "keeps_a" => %{"kept_by" => "keeps_a"},
                  "keeps_b" => %{"kept_by" => "keeps_b"}
                }
              }} == Mirror.upload("file.txt", source("hi"), ctx(:state_mirror))

      assert {:ok, %{state: %{"keeps_b" => %{"kept_by" => "keeps_b"}}}} ==
               Mirror.upload("file.txt", source("hi"), ctx(:mirror_state))
    end

    test "keeps no state when no child keeps one" do
      assert {:ok, %{}} == Mirror.upload("file.txt", source("hi"), ctx(:mirror))
    end

    test "stops at a child's error, deletes the file from the children that stored it, and returns the error" do
      assert {:error, %Unavailable{reason: 503}} =
               Mirror.upload("file.txt", source("hi"), ctx(:failing_mirror))

      refute stored?(@primary_table, "file.txt")
    end

    test "the delete after a child's error gives each child that stored the state it returned" do
      assert {:error, %Unavailable{reason: 503}} =
               Mirror.upload("file.txt", source("hi"), ctx(:keeps_then_fails))

      assert_received {:delete, :keeps_a, %{"kept_by" => "keeps_a"}}
      refute stored?(@secondary_table, "file.txt")
      # the child after the failing one was never written to
      refute_received {:delete, :keeps_b, _}
    end

    test "a child's result that upload/3 may not return is the Mirror's error" do
      assert {:error, %ArgumentError{message: message}} =
               Mirror.upload("file.txt", source("hi"), ctx(:bare_mirror))

      assert message =~ "#{inspect(BareOk)}.upload/3 returned :ok"
      refute stored?(@primary_table, "file.txt")
    end
  end

  describe "reads" do
    test "come from the primary when it has the file" do
      put(@primary_table, "file.txt", "primary-bytes")
      put(@secondary_table, "file.txt", "secondary-bytes")

      assert {:ok, "primary-bytes"} = read(Mirror, "file.txt", ctx(:mirror))
    end

    test "fall through to the mirror at NotFound" do
      put(@secondary_table, "file.txt", "secondary-bytes")

      assert {:ok, "secondary-bytes"} = read(Mirror, "file.txt", ctx(:mirror))
      assert {:ok, stream} = Mirror.stream("file.txt", ctx(:mirror), range: {0, 5})
      assert Enum.join(stream) == "second"
      assert {:ok, %{byte_size: 15}} = Mirror.head("file.txt", ctx(:mirror))
    end

    test "are NotFound when no child has the file" do
      assert {:error, %NotFound{operation: :stream, key: "missing.txt", service: :mirror}} =
               read(Mirror, "missing.txt", ctx(:mirror))

      assert {:error, %NotFound{operation: :head}} = Mirror.head("missing.txt", ctx(:mirror))
    end

    test "return an error other than NotFound as it is" do
      put(@secondary_table, "file.txt", "secondary-bytes")

      assert {:error, %Unavailable{reason: :timeout}} =
               read(Mirror, "file.txt", ctx(:erroring_mirror))
    end

    test "pass the context on, with the child's name and options" do
      Mirror.upload("file.txt", source("hello"), ctx(:mirror))
      assert {:ok, "hello"} = read(Mirror, "file.txt", ctx(:mirror))

      md5 = Base.encode64(:crypto.hash(:md5, "hello"))
      assert {:ok, %{checksum: {:md5, ^md5}}} = Mirror.head("file.txt", ctx(:mirror))
    end
  end

  describe "an upload" do
    test "whose source does not match is refused by the primary, with its name" do
      assert {:error, %AshStorage.Error.ChecksumMismatch{service: :primary, operation: :upload}} =
               Mirror.upload("file.txt", mismatched_source("hello"), ctx(:mirror))

      assert {:error, %NotFound{}} = Mirror.head("file.txt", ctx(:mirror))
    end
  end

  test "each child gets the entry under its name back" do
    state = %{
      "keeps_a" => %{"kept_by" => "keeps_a"},
      "keeps_b" => %{"kept_by" => "keeps_b"}
    }

    ctx = %{ctx(:state_mirror) | state: state}

    assert {:error, %NotFound{}} = read(Mirror, "file.txt", ctx)
    assert_received {:download, :keeps_a, %{"kept_by" => "keeps_a"}}
    assert_received {:download, :keeps_b, %{"kept_by" => "keeps_b"}}

    assert :ok = Mirror.delete("file.txt", ctx)
    assert_received {:delete, :keeps_a, %{"kept_by" => "keeps_a"}}
    assert_received {:delete, :keeps_b, %{"kept_by" => "keeps_b"}}
  end

  test "each child keeps its state when the primary and a mirror swap roles" do
    assert {:ok, %{state: state}} = Mirror.upload("file.txt", source("hi"), ctx(:a_then_b))

    # the definition changed: keeps_b is the primary now
    ctx = %{ctx(:b_then_a) | state: state}

    assert {:error, %NotFound{}} = read(Mirror, "file.txt", ctx)
    assert_received {:download, :keeps_b, %{"kept_by" => "keeps_b"}}
    assert_received {:download, :keeps_a, %{"kept_by" => "keeps_a"}}

    assert :ok = Mirror.delete("file.txt", ctx)
    assert_received {:delete, :keeps_b, %{"kept_by" => "keeps_b"}}
    assert_received {:delete, :keeps_a, %{"kept_by" => "keeps_a"}}
  end

  describe "delete/2" do
    test "deletes from every child" do
      Mirror.upload("file.txt", source("data"), ctx(:mirror))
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

  test "url/3 only consults the primary, with the URL options" do
    assert {:ok, "http://primary.test/photo.jpg?disposition=attachment"} ==
             Mirror.url(
               "photo.jpg",
               ctx(:mirror),
               %AshStorage.Service.UrlOptions{disposition: :attachment}
             )

    # a primary that does not grant :url
    assert {:error, %AshStorage.Error.Unsupported{capability: :url, service: :erroring_download}} =
             Mirror.url("photo.jpg", ctx(:erroring_mirror), %AshStorage.Service.UrlOptions{})
  end

  test "grants :logical_checksum, :range and :serve_by_key when every child does, the primary's URL grants, and no direct upload" do
    assert [:logical_checksum, :range, :serve_by_key, :url, :url_disposition] ==
             Mirror.capabilities(ctx(:mirror))

    refute function_exported?(Mirror, :direct_upload, 3)

    # a primary that grants nothing, and a mirror that grants all of them
    assert [] == Mirror.capabilities(ctx(:erroring_mirror))
  end

  test "a child with :tenant_opts gets the Mirror's tenant" do
    tenant = "acme"
    table = :"#{__MODULE__}.#{tenant}"
    TestService.start(name: table)
    TestService.reset!(name: table)

    assert {:ok, %{}} ==
             Mirror.upload("file.txt", source("hello"), ctx(:tenant_mirror, tenant: tenant))

    assert stored?(table, "file.txt")
    assert stored?(@secondary_table, "file.txt")
  end

  test "a child with :tenant_opts gets the blob's tenant when the call gives none" do
    tenant = "from-blob"
    table = :"#{__MODULE__}.#{tenant}"
    TestService.start(name: table)
    TestService.reset!(name: table)

    blob = Ash.Resource.put_metadata(struct(Blob), :tenant, tenant)

    assert {:ok, %{}} ==
             Mirror.upload("file.txt", source("hello"), ctx(:tenant_mirror, blob: blob))

    assert stored?(table, "file.txt")
  end

  describe "a child that resolves to a Mirror when the Mirror is used" do
    # The Mirror itself is refused when it is resolved, as every name that
    # leads back to the service asking for it
    for {title, children, reason, resolve?} <- [
          {"the Mirror itself", [primary: :primary, mirrors: [:configured]],
           {:service_cycle, "configured"}, true},
          {"another Mirror", [primary: :mirror], {:mirror_as_child, "mirror"}, false}
        ] do
      test "fails every call, before any child is called: #{title}" do
        Application.put_env(:ash_storage, Blob,
          services: [configured: {Mirror, unquote(children)}]
        )

        ctx = ctx(:configured)
        reason = unquote(Macro.escape(reason))
        operation = fn operation -> if unquote(resolve?), do: :resolve, else: operation end
        [upload, delete, stream] = Enum.map([:upload, :delete, :stream], operation)

        assert {:error, %AshStorage.Error.Invalid{operation: ^upload, reason: ^reason}} =
                 Mirror.upload("file.txt", source("hello"), ctx)

        refute stored?(@primary_table, "file.txt")

        assert {:error, %AshStorage.Error.Invalid{operation: ^delete, reason: ^reason}} =
                 Mirror.delete("file.txt", ctx)

        assert {:error,
                %AshStorage.Error.Invalid{
                  operation: ^stream,
                  reason: ^reason,
                  service: :configured
                }} = Mirror.stream("file.txt", ctx, [])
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
             read(Mirror, "file.txt", ctx(:configured))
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
           ":m is defined with `:services`, which AshStorage.Service.Test does not read"},
          {"`:decode_body` on S3", DecodeBody,
           "service :m, {AshStorage.Service.S3, bucket: \"b\", decode_body: true}",
           ":m is defined with `:decode_body`, which AshStorage.Service.S3 no longer reads"},
          {"`:content_type` on S3", S3ContentType,
           "service :m, {AshStorage.Service.S3, bucket: \"b\", content_type: \"text/plain\"}",
           ":m is defined with `:content_type`, which AshStorage.Service.S3 no longer reads"},
          {"`:max_size` on S3", S3MaxSize,
           "service :m, {AshStorage.Service.S3, bucket: \"b\", max_size: 10}",
           ":m is defined with `:max_size`, which AshStorage.Service.S3 no longer reads"},
          {"a `:read_pool_size` of S3 that is not a positive integer", S3ReadPoolSize,
           "service :m, {AshStorage.Service.S3, bucket: \"b\", read_pool_size: 0}",
           ":m is defined with `:read_pool_size` that is not a positive integer"},
          {"a `:read_pool_timeout` of S3 that is not a positive integer", S3ReadPoolTimeout,
           "service :m, {AshStorage.Service.S3, bucket: \"b\", read_pool_timeout: \"5\"}",
           ":m is defined with `:read_pool_timeout` that is not a positive integer"},
          {"a `:read_pool_size` of AzureBlob that is not a positive integer", AzureReadPoolSize,
           "service :m, {AshStorage.Service.AzureBlob, account: \"a\", read_pool_size: -1}",
           ":m is defined with `:read_pool_size` that is not a positive integer"}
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

      for service <- [AshStorage.Service.S3, AshStorage.Service.AzureBlob],
          option <- [:read_pool_size, :read_pool_timeout] do
        Application.put_env(:ash_storage, module,
          services: [configured: {service, [{option, "pool-option-value"}]}]
        )

        error = assert_raise ArgumentError, fn -> AshStorage.Services.validate!(module) end

        assert error.message =~
                 ":configured is defined with `#{inspect(option)}` that is not a positive integer"

        refute error.message =~ "pool-option-value"

        Application.put_env(:ash_storage, module,
          services: [configured: {service, [{option, 3}]}]
        )

        assert :ok = AshStorage.Services.validate!(module)
      end

      for service <- [AshStorage.Service.S3, AshStorage.Service.AzureBlob] do
        Application.put_env(:ash_storage, module,
          services: [configured: {service, decode_body: false}]
        )

        error = assert_raise ArgumentError, fn -> AshStorage.Services.validate!(module) end

        assert error.message =~
                 ":configured is defined with `:decode_body`, which #{inspect(service)} no longer"
      end

      for {service, option} <- [
            {AshStorage.Service.S3, {:content_type, "text/plain"}},
            {AshStorage.Service.S3, {:max_size, 10}},
            {AshStorage.Service.AzureBlob, {:direct_upload_expires_in, 60}}
          ] do
        Application.put_env(:ash_storage, module,
          services: [configured: {service, [{:bucket, "b"}, option]}]
        )

        error = assert_raise ArgumentError, fn -> AshStorage.Services.validate!(module) end

        assert error.message =~
                 ":configured is defined with `#{inspect(elem(option, 0))}`, " <>
                   "which #{inspect(service)} no longer reads"
      end

      Application.put_env(:ash_storage, module, services: [configured: {Mirror, primary: :one}])
      assert :ok = AshStorage.Services.validate!(module)
    end
  end
end
