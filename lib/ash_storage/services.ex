defmodule AshStorage.Services do
  @moduledoc """
  Resolves the named services of a blob resource.

  A blob resource declares its services in its `services` section, each
  under a name, and may define them there:

      defmodule MyApp.Storage.Blob do
        use Ash.Resource,
          otp_app: :my_app,
          domain: MyApp.Storage,
          extensions: [AshStorage.BlobResource]

        services do
          service :local, {AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}
          service :primary
        end
      end

  A service without a definition there is defined in the application's
  configuration, under the blob resource's `otp_app`:

      # config/runtime.exs
      config :my_app, MyApp.Storage.Blob,
        services: [
          primary: {AshStorage.Service.S3, bucket: "acme", region: "eu-west-1"}
        ]

  ## Resolution

  `fetch/3` gives the definition of a name:

  1. The name must be one the blob resource declares, or the result is
     `AshStorage.Error.UnknownService` with the reason `:not_declared`. A
     name given as text, as a blob's row stores it, is compared with the
     declared names as text, and no atom is made from it.
  2. The definition is the one in the configuration when the blob resource
     has an `otp_app` and the configuration has the name, else the one in
     the `services` section, else `AshStorage.Error.UnknownService` with the
     reason `:not_defined`. A definition in the configuration replaces the
     one in the section whole.

  The configuration is read on each call, so a value set in
  `config/runtime.exs`, or changed while the application runs, is the one
  used. A key in the configuration that the blob resource does not declare
  is ignored here and reported by `validate!/1`.

  Two names can define the same place, such as one bucket. Do not do that:
  a key is unique per name, so two blobs could then be given one file.

  ## Checking at boot

  Call `validate!/1` when the application starts, for example first thing in
  `c:Application.start/2`:

      def start(_type, _args) do
        AshStorage.Services.validate!(MyApp.Storage.Blob)
        # ...
      end

  It raises when a declared name has no definition, among other problems,
  instead of the first upload or read failing.
  """

  alias AshStorage.Error.{Invalid, UnknownService}

  @type name :: atom()
  @type definition :: {module(), keyword()}

  @doc "The names the blob resource declares, in the order of its `services` section."
  @spec names(Ash.Resource.t()) :: [name()]
  def names(blob_resource) do
    blob_resource
    |> AshStorage.BlobResource.Info.services()
    |> Enum.map(& &1.name)
  end

  @doc """
  The definition of the service `name` on `blob_resource`: `{:ok, {module,
  options}}`, or `{:error, error}` with `AshStorage.Error.UnknownService`,
  or `AshStorage.Error.Invalid` for a definition in the configuration that
  is not a `{module, options}` tuple. See "Resolution" above.
  """
  @spec fetch(Ash.Resource.t(), name() | String.t(), keyword()) ::
          {:ok, definition()} | {:error, UnknownService.t() | Invalid.t()}
  def fetch(blob_resource, name, _opts \\ []) when is_atom(name) or is_binary(name) do
    with {:ok, declared} <- declared(blob_resource, name) do
      case configured(blob_resource, declared.name) do
        {:ok, definition} ->
          checked(definition, declared.name)

        :error when is_nil(declared.definition) ->
          {:error,
           %UnknownService{
             blob_resource: blob_resource,
             name: declared.name,
             reason: :not_defined
           }}

        :error ->
          {:ok, declared.definition}
      end
    end
  end

  @doc "As `fetch/3`, but raises the error."
  @spec fetch!(Ash.Resource.t(), name() | String.t(), keyword()) :: definition()
  def fetch!(blob_resource, name, opts \\ []) do
    case fetch(blob_resource, name, opts) do
      {:ok, definition} -> definition
      {:error, error} -> raise error
    end
  end

  @doc """
  Checks the services of one blob resource, or of several, and raises one
  `ArgumentError` that lists every problem found:

  - a declared name without a definition, in the section or in the
    configuration;
  - a key of the configuration's `services` that the blob resource does not
    declare;
  - a definition that is not a `{module, options}` tuple with a keyword
    list, or whose module cannot be loaded.

  The message names the blob resources, the services and the modules, and
  holds no option value. It returns `:ok` when there is no problem. It calls
  no service and opens no connection.
  """
  @spec validate!(Ash.Resource.t() | [Ash.Resource.t()]) :: :ok
  def validate!(blob_resources) do
    case blob_resources |> List.wrap() |> Enum.flat_map(&problems/1) do
      [] ->
        :ok

      problems ->
        raise ArgumentError,
              "the storage services are not configured correctly:\n\n" <>
                Enum.map_join(problems, "\n", &("  * " <> &1))
    end
  end

  defp problems(blob_resource) do
    declared = AshStorage.BlobResource.Info.services(blob_resource)

    {config, config_problems} = config_services(blob_resource)

    undeclared =
      for {name, _definition} <- config,
          not Enum.any?(declared, &(&1.name == name)) do
        "#{inspect(blob_resource)}: the configuration defines #{inspect(name)}, " <>
          "which the blob resource does not declare"
      end

    definitions =
      Enum.flat_map(declared, fn service ->
        case List.keyfind(config, service.name, 0) do
          {_name, definition} -> definition_problems(blob_resource, service.name, definition)
          nil when is_nil(service.definition) -> [not_defined(blob_resource, service.name)]
          nil -> definition_problems(blob_resource, service.name, service.definition)
        end
      end)

    config_problems ++ undeclared ++ definitions
  end

  defp not_defined(blob_resource, name) do
    where =
      case otp_app(blob_resource) do
        nil -> "the blob resource has no `otp_app`"
        otp_app -> "and `config #{inspect(otp_app)}, #{inspect(blob_resource)}` has no definition"
      end

    "#{inspect(blob_resource)}: #{inspect(name)} is declared without a definition, " <> where
  end

  defp definition_problems(blob_resource, name, {module, opts})
       when is_atom(module) and is_list(opts) do
    cond do
      not Keyword.keyword?(opts) ->
        ["#{inspect(blob_resource)}: the options of #{inspect(name)} are not a keyword list"]

      not Code.ensure_loaded?(module) ->
        [
          "#{inspect(blob_resource)}: #{inspect(name)} names #{inspect(module)}, which cannot be loaded"
        ]

      true ->
        []
    end
  end

  defp definition_problems(blob_resource, name, _definition) do
    ["#{inspect(blob_resource)}: #{inspect(name)} is not defined as a `{module, options}` tuple"]
  end

  # The configuration's services as a list of pairs, and what is wrong with
  # its shape
  defp config_services(blob_resource) do
    case raw_config(blob_resource) do
      nil ->
        {[], []}

      services when is_list(services) ->
        if Enum.all?(services, &match?({name, _} when is_atom(name), &1)),
          do: {services, []},
          else: {[], [config_shape(blob_resource)]}

      _ ->
        {[], [config_shape(blob_resource)]}
    end
  end

  defp config_shape(blob_resource) do
    "#{inspect(blob_resource)}: the configuration's `services` is not a keyword list " <>
      "of names and definitions"
  end

  # The declared service a name refers to. Text is compared with the
  # declared names as text, so that no atom is made from a stored value.
  defp declared(blob_resource, name) do
    services = AshStorage.BlobResource.Info.services(blob_resource)

    found =
      if is_binary(name),
        do: Enum.find(services, &(Atom.to_string(&1.name) == name)),
        else: Enum.find(services, &(&1.name == name))

    case found do
      nil ->
        {:error, %UnknownService{blob_resource: blob_resource, name: name, reason: :not_declared}}

      service ->
        {:ok, service}
    end
  end

  defp configured(blob_resource, name) do
    case raw_config(blob_resource) do
      services when is_list(services) ->
        case List.keyfind(services, name, 0) do
          {^name, definition} -> {:ok, definition}
          nil -> :error
        end

      _ ->
        :error
    end
  end

  defp checked({module, opts} = definition, _name) when is_atom(module) and is_list(opts),
    do: {:ok, definition}

  defp checked(_definition, name),
    do: {:error, %Invalid{service: name, operation: :resolve, reason: :invalid_definition}}

  defp raw_config(blob_resource) do
    case otp_app(blob_resource) do
      nil -> nil
      otp_app -> otp_app |> Application.get_env(blob_resource, []) |> services_key()
    end
  end

  defp services_key(config) when is_list(config), do: Keyword.get(config, :services)
  defp services_key(_config), do: nil

  defp otp_app(blob_resource), do: Spark.Dsl.Extension.get_persisted(blob_resource, :otp_app)
end
