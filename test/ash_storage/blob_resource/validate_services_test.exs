defmodule AshStorage.BlobResource.ValidateServicesTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias AshStorage.BlobResource.Verifiers.ValidateServices

  # Compiles a blob resource with `services` and the `use` options in
  # `use_opts`; returns it with what the compile printed
  defp compile(name, use_opts, services) do
    module = Module.concat(__MODULE__, name)

    output =
      capture_io(:stderr, fn ->
        Code.compile_string("""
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
        """)
      end)

    {module, output}
  end

  test "a name without a definition needs otp_app" do
    {module, output} = compile(NoOtpApp, "", "service :primary\nservice :backup")

    assert {:error, %Spark.Error.DslError{path: [:services], message: message}} =
             ValidateServices.verify(module.spark_dsl_config())

    assert message =~ ":primary, :backup without a definition"
    assert message =~ "has no `otp_app`"
    assert output =~ ":primary, :backup without a definition"
  end

  test "names with definitions need no otp_app" do
    {module, output} =
      compile(Defined, "", ~s(service :local, {AshStorage.Service.Disk, root: "priv/storage"}))

    assert :ok = ValidateServices.verify(module.spark_dsl_config())
    # stderr is shared with the tests that run at the same time
    refute output =~ inspect(module)

    assert [%AshStorage.ServiceDefinition{name: :local}] =
             AshStorage.BlobResource.Info.services(module)
  end

  test "with otp_app a name needs no definition" do
    {module, output} = compile(WithOtpApp, "otp_app: :ash_storage,", "service :primary")

    assert :ok = ValidateServices.verify(module.spark_dsl_config())
    # stderr is shared with the tests that run at the same time
    refute output =~ inspect(module)
  end

  test "a definition that is not a {module, options} tuple does not compile, and its options are not printed" do
    for {name, definition} <- [
          {BareModule, "AshStorage.Service.Disk"},
          {NotKeyword, ~s({AshStorage.Service.Disk, ["very-secret"]})},
          {Triple, ~s({AshStorage.Service.Disk, [root: "very-secret"], :extra})}
        ] do
      error =
        assert_raise Spark.Error.DslError, fn ->
          compile(name, "", "service :local, #{definition}")
        end

      assert Exception.message(error) =~ "expected"
      refute Exception.message(error) =~ "very-secret"
    end
  end

  test "a name declared twice is refused" do
    {_module, output} =
      compile(Twice, "otp_app: :ash_storage,", "service :primary\nservice :primary")

    # Spark prints a verifier's error as a compile warning
    assert output =~ "Got duplicate AshStorage.ServiceDefinition: primary"
  end
end
