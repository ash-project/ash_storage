defmodule AshStorage.ServiceDefinition do
  @moduledoc false
  # A service declared in a blob resource's `services` section.
  #
  # - `:name` - the service's name, an atom such as `:primary`
  # - `:definition` - `{module, options}`, or `nil` when the application's
  #   configuration defines the service
  #
  # See `AshStorage.Services` for how a name is resolved.
  defstruct [:name, :definition, :__identifier__, :__spark_metadata__]

  @type t :: %__MODULE__{
          name: atom(),
          definition: AshStorage.Services.definition() | nil
        }

  @schema [
    name: [
      type: :atom,
      required: true,
      doc: """
      The service's name, unique within the blob resource. Hosts name the
      service with it, and a blob's row stores it.
      """
    ],
    definition: [
      type: {:custom, __MODULE__, :validate_definition, []},
      required: false,
      doc: """
      The service, as `{module, options}`. Without it, the blob resource's
      configuration under its `otp_app` defines the service; a definition
      there replaces this one. The options may hold `:tenant_opts`, a
      function of the tenant whose result is merged over them: a named
      capture of arity 1, an anonymous function (allowed here, not in the
      configuration; it becomes a function of the resource, so it cannot use
      variables from around it), or `{module, function, extra_args}`; see
      `AshStorage.Services`.
      """
    ]
  ]

  @doc false
  def schema, do: @schema

  @doc false
  # Checks the form of a definition and never puts the options into the
  # message, which Spark prints in the compile error: they can hold
  # credentials.
  @spec validate_definition(term()) ::
          {:ok, AshStorage.Services.definition()} | {:error, String.t()}
  def validate_definition({module, opts} = definition) when is_atom(module) and is_list(opts) do
    cond do
      not Keyword.keyword?(opts) ->
        {:error, "expected the options of #{inspect(module)} to be a keyword list"}

      problem =
          Keyword.has_key?(opts, :tenant_opts) &&
            AshStorage.Services.tenant_opts_problem(Keyword.get(opts, :tenant_opts)) ->
        {:error, problem}

      true ->
        {:ok, definition}
    end
  end

  def validate_definition(_definition),
    do: {:error, "expected a `{module, options}` tuple, with the options as a keyword list"}
end
