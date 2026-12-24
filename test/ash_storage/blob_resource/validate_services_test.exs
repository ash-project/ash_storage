defmodule AshStorage.BlobResource.ValidateServicesTest do
  use ExUnit.Case, async: true

  import AshStorage.Test.CompileError

  alias AshStorage.BlobResource.Verifiers.ValidateServices

  # Refuses its options, and says which definitions it was given
  defmodule Refusing do
    @moduledoc false
    use AshStorage.Service

    @impl true
    def capabilities(_ctx), do: []

    @impl true
    def upload(_key, _source, _ctx), do: {:ok, %{}}

    @impl true
    def stream(_key, _ctx, _opts), do: {:ok, []}

    @impl true
    def head(_key, _ctx), do: {:ok, %{byte_size: 0, checksum: nil, content_type: nil}}

    @impl true
    def delete(_key, _ctx), do: :ok

    @impl true
    def validate_options(ctx, definitions),
      do: {:error, ["is refused with #{inspect(ctx.service_opts)}", inspect(definitions)]}
  end

  # Compiles a blob resource with `services` and the `use` options in
  # `use_opts`; returns it with what the compile printed
  defp compile(name, use_opts, services) do
    module = Module.concat(__MODULE__, name)
    {module, compile(source(module, use_opts, services))}
  end

  defp source(module, use_opts, services) do
    resource(module, [AshStorage.BlobResource], "services do\n #{services}\n end", use: use_opts)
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
      module = Module.concat(__MODULE__, name)
      error = compile_error(source(module, "", "service :local, #{definition}"))

      assert Exception.message(error) =~ "expected"
      refute Exception.message(error) =~ "very-secret"
    end
  end

  test "a service defined in the section checks its options" do
    {module, output} =
      compile(
        Checked,
        "otp_app: :ash_storage,",
        "service :local, {#{inspect(Refusing)}, a: 1}\nservice :primary"
      )

    assert {:error, %Spark.Error.DslError{path: [:services], message: message}} =
             ValidateServices.verify(module.spark_dsl_config())

    assert message ==
             ":local is refused with [a: 1]\n" <>
               ":local #{inspect(%{local: {Refusing, a: 1}, primary: nil})}"

    # Spark prints a verifier's error as a compile warning
    assert output =~ ":local is refused with [a: 1]"
  end

  test "a name declared twice is refused" do
    {_module, output} =
      compile(Twice, "otp_app: :ash_storage,", "service :primary\nservice :primary")

    # Spark prints a verifier's error as a compile warning
    assert output =~ "Got duplicate AshStorage.ServiceDefinition: primary"
  end
end
