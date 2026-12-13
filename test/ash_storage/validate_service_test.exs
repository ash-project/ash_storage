defmodule AshStorage.ValidateServiceTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias AshStorage.Verifiers.ValidateService

  # A blob resource that declares `:local` and `:archive`, and an attachment
  # resource over it for the hosts below
  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      services: [
        local: {AshStorage.Service.Test, []},
        archive: {AshStorage.Service.Test, []}
      ],
      hosts: [
        {"named", AshStorage.ValidateServiceTest.Named},
        {"undeclared", AshStorage.ValidateServiceTest.Undeclared},
        {"undeclared_attachment", AshStorage.ValidateServiceTest.UndeclaredAttachment},
        {"tuple", AshStorage.ValidateServiceTest.Tuple},
        {"attachment_tuple", AshStorage.ValidateServiceTest.AttachmentTuple}
      ]
  end

  # Compiles a host over `Storage` with the `storage` entries given; returns
  # it with what the compile printed
  defp compile(name, storage) do
    module = Module.concat(__MODULE__, name)

    output =
      capture_io(:stderr, fn ->
        Code.compile_string("""
        defmodule #{inspect(module)} do
          use Ash.Resource,
            domain: AshStorage.Test.OpenDomain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshStorage]

          ets do
            private? true
          end

          storage do
            blob_resource AshStorage.ValidateServiceTest.Storage.Blob
            attachment_resource AshStorage.ValidateServiceTest.Storage.Attachment
            #{storage}
          end

          attributes do
            uuid_primary_key :id
          end
        end
        """)
      end)

    {module, output}
  end

  test "names the blob resource declares compile" do
    {module, output} =
      compile(Named, "service :local\nhas_one_attached :avatar, service: :archive")

    assert :ok = ValidateService.verify(module.spark_dsl_config())
    # stderr is shared with the tests that run at the same time
    refute output =~ inspect(module)
  end

  test "a host's name the blob resource does not declare is refused, with the declared ones" do
    {module, output} = compile(Undeclared, "service :primary\nhas_one_attached :avatar")

    assert {:error, %Spark.Error.DslError{path: [:storage, :service], message: message}} =
             ValidateService.verify(module.spark_dsl_config())

    assert message =~ "names the service :primary, which its blob resource"
    assert message =~ "It declares: :test, :refusing, :failing_delete, :local, :archive."
    # Spark prints a verifier's error as a compile warning
    assert output =~ "names the service :primary"
  end

  test "an attachment's name the blob resource does not declare is refused" do
    {module, _output} =
      compile(UndeclaredAttachment, "service :local\nhas_many_attached :files, service: :backup")

    assert {:error, %Spark.Error.DslError{path: path, message: message}} =
             ValidateService.verify(module.spark_dsl_config())

    assert path == [:storage, :has_many_attached, :files, :service]
    assert message =~ "names the service :backup"
  end

  test "a service given as a tuple does not compile" do
    for {name, storage} <- [
          {Tuple, ~s(service {AshStorage.Service.Disk, root: "priv/storage"})},
          {AttachmentTuple,
           ~s(has_one_attached :avatar, service: {AshStorage.Service.Disk, root: "priv/storage"})}
        ] do
      error = assert_raise Spark.Error.DslError, fn -> compile(name, storage) end

      assert Exception.message(error) =~ "invalid value for :service option: expected atom"
    end
  end
end
