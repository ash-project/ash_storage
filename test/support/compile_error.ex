defmodule AshStorage.Test.CompileError do
  @moduledoc false
  # Compiles resources from source while a test runs, for the tests of what a
  # compile refuses or warns about

  import ExUnit.Assertions
  import ExUnit.CaptureIO

  @doc """
  Compiles `source` and returns what the compile printed to standard error,
  which Spark also gives the errors of its verifiers, as warnings.
  """
  def compile(source), do: capture_io(:stderr, fn -> Code.compile_string(source) end)

  @doc "The `Spark.Error.DslError` that compiling `source` raises."
  def compile_error(source) do
    assert_raise Spark.Error.DslError, fn -> compile(source) end
  end

  @doc """
  The source of `module`, an ETS resource with `extensions`, the attribute
  `:id`, and the sections in `body`. The option `:use` is text to put before
  the options of `use Ash.Resource`, such as `"otp_app: :my_app,"`.
  """
  def resource(module, extensions, body, opts \\ []) do
    """
    defmodule #{inspect(module)} do
      use Ash.Resource,
        #{opts[:use]}
        domain: AshStorage.Test.OpenDomain,
        data_layer: Ash.DataLayer.Ets,
        extensions: #{inspect(extensions)}

      ets do
        private? true
      end

      #{body}

      attributes do
        uuid_primary_key :id
      end
    end
    """
  end

  @doc """
  Compiles `module`, a blob resource with `otp_app: :ash_storage` and the
  entries `services` in its `services` section. Returns the message of the
  section's verifier, `nil` when it finds nothing, and what the compile
  printed.
  """
  def compile_services(module, services) do
    output =
      module
      |> resource([AshStorage.BlobResource], "services do\n #{services}\n end",
        use: "otp_app: :ash_storage,"
      )
      |> compile()

    case AshStorage.BlobResource.Verifiers.ValidateServices.verify(module.spark_dsl_config()) do
      :ok -> {nil, output}
      {:error, %Spark.Error.DslError{path: [:services], message: message}} -> {message, output}
    end
  end

  @doc """
  What `AshStorage.Services.validate!/1` does for `module`, a blob resource
  of `compile_services/2`, with `definitions` in its configuration: `:ok`,
  or the message it raises.
  """
  def validate_services(module, definitions) do
    Application.put_env(:ash_storage, module, services: definitions)
    AshStorage.Services.validate!(module)
  rescue
    error in ArgumentError -> error.message
  after
    Application.delete_env(:ash_storage, module)
  end

  @doc """
  The source of `module`, a host whose `storage` section holds `entries`.

  Options:

    * `:storage` - a module that holds the attachment resource, as
      `Attachment`; or
    * `:attachment` - the attachment resource, by default
      `AshStorage.Test.Attachment`
    * `:service` - the host's service, `:test` by default; `nil` leaves it out
    * `:body` - further sections
  """
  def host(module, entries, opts \\ []) do
    storage = Keyword.get(opts, :storage, AshStorage.Test)
    attachment = Keyword.get(opts, :attachment, Module.concat(storage, Attachment))
    service = Keyword.get(opts, :service, :test)

    resource(module, [AshStorage], """
    storage do
      #{if service, do: "service #{inspect(service)}"}
      attachment_resource #{inspect(attachment)}
      #{entries}
    end

    #{opts[:body]}
    """)
  end
end
