defmodule AshStorage.ValidateMultitenancyTest do
  # The compile warning for a host without multitenancy over storage resources
  # that require a tenant.
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias AshStorage.Verifiers.ValidateMultitenancy

  @silent_cases [
    {"a multitenant host", AttributeBlob, ContextAttachment, :host},
    {"storage resources without multitenancy", PlainBlob, PlainAttachment, nil},
    {"storage resources with global? true", GlobalBlob, GlobalAttachment, nil},
    {"a multitenant host over storage resources without one", PlainBlob, PlainAttachment, :host}
  ]

  # The hosts compiled below, by the name given to `compile_host/4`; each
  # attachment resource lists all of them
  @host_names [
                :scoped_blob,
                :scoped_attachment,
                :runtime,
                :destroy_blob_scoped,
                :destroy_attachment_scoped
              ] ++ Enum.map(@silent_cases, &String.replace(elem(&1, 0), ~r/\W+/, "_"))

  @hosts Enum.map_join(@host_names, "\n", fn name ->
           ~s(host "#{name}", #{inspect(Module.concat(__MODULE__, Macro.camelize("#{name}_host")))})
         end)

  @tenancies [
    Plain: "",
    Context: "multitenancy do\n strategy :context\n end",
    Attribute: "multitenancy do\n strategy :attribute\n attribute :org_id\n end",
    Global: "multitenancy do\n strategy :attribute\n attribute :org_id\n global? true\n end"
  ]

  # Storage resources with each kind of multitenancy, ETS, for the hosts
  # compiled below: a blob resource of each kind, such as `PlainBlob`, and for
  # each blob resource an attachment resource of each kind that names it, such
  # as `PlainBlob.ContextAttachment`, since a host's `blob_resource` has to be
  # the one its `attachment_resource` names. The blob resources come first.
  @fixtures Enum.map(@tenancies, fn {name, tenancy} ->
              {"#{name}Blob", "AshStorage.BlobResource",
               "blob do\n end\n services do\n service :test, {AshStorage.Service.Test, []}\n end",
               tenancy}
            end) ++
              for(
                {blob, _} <- @tenancies,
                {name, tenancy} <- @tenancies,
                do:
                  {"#{blob}Blob.#{name}Attachment", "AshStorage.AttachmentResource",
                   "attachment do\n blob_resource(#{inspect(__MODULE__)}.#{blob}Blob)\n " <>
                     "#{@hosts}\n end", tenancy}
              )

  for {module, extension, section, tenancy} <- @fixtures do
    Code.compile_string("""
    defmodule #{inspect(__MODULE__)}.#{module} do
      @moduledoc false
      use Ash.Resource,
        domain: AshStorage.Test.OpenDomain,
        data_layer: Ash.DataLayer.Ets,
        extensions: [#{extension}]

      #{section}

      #{tenancy}

      attributes do
        uuid_primary_key :id
        attribute :org_id, :string, public?: true
      end
    end
    """)
  end

  # Compiles a host over `blob` and its attachment resource of the kind
  # `attachment`, with multitenancy when `tenancy` is given, and returns it
  # with what the compile printed, which is captured to keep the warnings out
  # of the test output
  defp compile_host(name, blob, attachment, tenancy \\ "") do
    module = Module.concat(__MODULE__, Macro.camelize("#{name}_host"))

    output =
      capture_io(:stderr, fn ->
        Code.compile_string("""
        defmodule #{inspect(module)} do
          use Ash.Resource,
            domain: AshStorage.Test.OpenDomain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshStorage]

          #{tenancy}

          storage do
            service(:test)
            blob_resource(#{inspect(Module.concat(__MODULE__, blob))})
            attachment_resource(#{inspect(Module.concat([__MODULE__, blob, attachment]))})

            has_one_attached(:cover)
          end

          attributes do
            uuid_primary_key :id
            attribute :org_id, :string, public?: true
          end

          actions do
            defaults [:read, :destroy, create: []]
          end
        end
        """)
      end)

    {module, output}
  end

  @host_tenancy """
  multitenancy do
    strategy :attribute
    attribute :org_id
  end
  """

  # Spark prints a verifier's error as a compile warning, from a process that
  # can still be printing when the compile returns, so the tests read the
  # error from the verifier rather than from the captured output
  defp warning(module) do
    case ValidateMultitenancy.verify(module.spark_dsl_config()) do
      :ok -> nil
      {:error, %Spark.Error.DslError{message: message}} -> message
    end
  end

  test "runs for every resource with storage" do
    assert ValidateMultitenancy in AshStorage.verifiers()
  end

  test "warns about a tenant-scoped blob resource" do
    {module, _output} = compile_host(:scoped_blob, AttributeBlob, PlainAttachment)
    message = warning(module)

    assert message =~ "#{inspect(module)} has no multitenancy"

    assert message =~
             "the blob resource #{inspect(__MODULE__.AttributeBlob)}, with the :attribute"

    refute message =~ "the attachment resource"
  end

  test "warns about a tenant-scoped attachment resource" do
    {module, _output} = compile_host(:scoped_attachment, PlainBlob, ContextAttachment)
    message = warning(module)

    assert message =~
             "the attachment resource #{inspect(__MODULE__.PlainBlob.ContextAttachment)}, with the " <>
               ":context"

    refute message =~ "the blob resource"
    assert message =~ "must pass a tenant, and fail\nwithout one"
    assert message =~ "global? true"
  end

  for {case_name, blob, attachment, tenancy} <- @silent_cases do
    tenancy = if tenancy == :host, do: @host_tenancy, else: ""

    test "silent for #{case_name}" do
      {module, _output} =
        compile_host(
          unquote(case_name) |> String.replace(~r/\W+/, "_"),
          unquote(blob),
          unquote(attachment),
          unquote(tenancy)
        )

      assert warning(module) == nil
    end
  end

  # What the warning says happens at run time
  test "the warned-about host works only for calls that pass a tenant" do
    {module, _output} = compile_host(:runtime, AttributeBlob, PlainAttachment)
    record = Ash.create!(module, %{})

    assert {:error, error} = AshStorage.Operations.attach(record, :cover, "x", filename: "x.txt")
    assert Exception.message(error) =~ "require a tenant"

    assert {:ok, %{blob: blob}} =
             AshStorage.Operations.attach(record, :cover, "x", filename: "x.txt", tenant: "org")

    assert blob.org_id == "org"
  end

  test "a destroy needs a tenant only when it reads tenant-scoped attachment rows" do
    {blob_scoped, _output} = compile_host(:destroy_blob_scoped, AttributeBlob, PlainAttachment)
    assert :ok = Ash.destroy(Ash.create!(blob_scoped, %{}))

    {attachment_scoped, _output} =
      compile_host(:destroy_attachment_scoped, PlainBlob, ContextAttachment)

    assert {:error, error} = Ash.destroy(Ash.create!(attachment_scoped, %{}))
    assert Exception.message(error) =~ "tenant"
  end
end
