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

  `fetch/3` gives the definition of a name, for the tenant given as its
  `:tenant` option:

  1. The name must be one the blob resource declares, or the result is
     `AshStorage.Error.UnknownService` with the reason `:not_declared`. A
     name given as text, as a blob's row stores it, is compared with the
     declared names as text, and no atom is made from it.
  2. The definition is the one in the configuration when the blob resource
     has an `otp_app` and the configuration has the name, else the one in
     the `services` section, else `AshStorage.Error.UnknownService` with the
     reason `:not_defined`. A definition in the configuration replaces the
     one in the section whole.
  3. `:tenant_opts` is taken out of the options and applied; see "Options
     from the tenant" below. The definition returned never holds it.

  The configuration is read on each call, so a value set in
  `config/runtime.exs`, or changed while the application runs, is the one
  used. A key in the configuration that the blob resource does not declare
  is ignored here and reported by `validate!/1`.

  Two names can define the same place, such as one bucket. Do not do that:
  a key is unique per name, so two blobs could then be given one file.

  ## Options from the tenant

  A definition's options may come in part from a function of the tenant,
  under the reserved key `:tenant_opts`. The module is fixed:

      services do
        service :primary,
                {AshStorage.Service.S3,
                 region: "eu-west-1", tenant_opts: &MyApp.Storage.s3_opts/1}
      end

      # in the configuration, where a release needs a value that can be
      # written to a file
      config :my_app, MyApp.Storage.Blob,
        services: [
          primary:
            {AshStorage.Service.S3,
             region: "eu-west-1", tenant_opts: {MyApp.Storage, :s3_opts, []}}
        ]

      # in MyApp.Storage
      def s3_opts(tenant), do: [bucket: "acme-\#{tenant}"]

  The value is a named capture of arity 1 or `{module, function,
  extra_args}`, called as `apply(module, function, [tenant | extra_args])`.
  In the `services` section an anonymous function is allowed as well: the
  resource compiles it into a named function, so it cannot use variables
  from around it (that does not compile). In the configuration it is
  refused, since a release cannot write it to its configuration file; use
  the `{module, function, extra_args}` form there. The function receives
  the tenant in the form the data layer stores, as `Ash.ToTenant.to_tenant/2`
  gives it, and returns a keyword list, which is merged over the fixed
  options, so it wins where both give a key. Anything else is
  `AshStorage.Error.Invalid` with the reason `:tenant_opts`. The key is
  removed before the service sees its options, so a service cannot be
  given an option of that name.

  The tenant is the one of the call, a change or a calculation, or a job;
  for an existing blob without one, the tenant the blob was read in, and
  under attribute multitenancy the blob's tenant attribute, turned back
  with the resource's `tenant_from_attribute`. Without a tenant the result
  is `AshStorage.Error.Invalid` with the reason `:tenant_required`, and the
  function is not called. A blob resource without multitenancy cannot use
  `:tenant_opts`: its rows carry no tenant, so a purge that starts from a
  row could not reach the file again. A definition without `:tenant_opts`
  never looks for a tenant.

  The function is called each time the service is resolved and is not
  cached, so it must be cheap, and it must not raise. It must give the same
  answer for the same tenant for as long as files stored under the name
  exist: nothing it returns is stored on the blob. To put new files
  elsewhere, declare a new name. A service that needs the tenant on every
  call can take it this way: `tenant_opts: {MyApp.Storage, :tenant, []}`
  with `def tenant(tenant), do: [tenant: tenant]`. `validate!/1` checks the
  form of `:tenant_opts`, not what the function answers.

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
  alias AshStorage.Service.Context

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
  def fetch(blob_resource, name, opts \\ []) when is_atom(name) or is_binary(name) do
    resolve(blob_resource, name, fn -> Keyword.get(opts, :tenant) end)
  end

  @doc false
  # As `fetch/3`, with the tenant from `tenant_fun`, which is called only
  # for a definition with `:tenant_opts`
  @spec resolve(Ash.Resource.t(), name() | String.t(), (-> term())) ::
          {:ok, definition()} | {:error, UnknownService.t() | Invalid.t()}
  def resolve(blob_resource, name, tenant_fun) do
    with {:ok, declared} <- declared(blob_resource, name),
         {:ok, definition} <- defined(blob_resource, declared) do
      apply_tenant_opts(blob_resource, declared.name, definition, tenant_fun)
    end
  end

  @doc false
  # The definition of `name` as declared or configured, with `:tenant_opts`
  # still in its options, and the name as an atom
  @spec definition(Ash.Resource.t(), name() | String.t()) ::
          {:ok, name(), definition()} | {:error, UnknownService.t() | Invalid.t()}
  def definition(blob_resource, name) do
    with {:ok, declared} <- declared(blob_resource, name),
         {:ok, definition} <- defined(blob_resource, declared) do
      {:ok, declared.name, definition}
    end
  end

  defp defined(blob_resource, declared) do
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

  defp apply_tenant_opts(blob_resource, name, {module, opts} = definition, tenant_fun) do
    if Keyword.has_key?(opts, :tenant_opts) do
      {tenant_opts, fixed} = Keyword.pop(opts, :tenant_opts)

      with {:ok, tenant} <- tenant(blob_resource, name, tenant_fun),
           {:ok, from_tenant} <- call_tenant_opts(tenant_opts, tenant, name) do
        {:ok, {module, Keyword.merge(fixed, from_tenant)}}
      end
    else
      {:ok, definition}
    end
  end

  # The tenant in the form the data layer stores; never looked for on a
  # blob resource without multitenancy
  defp tenant(blob_resource, name, tenant_fun) do
    tenant =
      if Ash.Resource.Info.multitenancy_strategy(blob_resource) do
        case tenant_fun.() do
          nil -> nil
          tenant -> Ash.ToTenant.to_tenant(tenant, blob_resource)
        end
      end

    if is_nil(tenant),
      do: {:error, %Invalid{service: name, operation: :resolve, reason: :tenant_required}},
      else: {:ok, tenant}
  end

  defp call_tenant_opts(tenant_opts, tenant, name) do
    result =
      cond do
        tenant_opts_problem(tenant_opts) ->
          :invalid

        is_function(tenant_opts) ->
          tenant_opts.(tenant)

        true ->
          with {module, function, args} <- tenant_opts,
               do: apply(module, function, [tenant | args])
      end

    if is_list(result) and Keyword.keyword?(result),
      do: {:ok, result},
      else: {:error, %Invalid{service: name, operation: :resolve, reason: :tenant_opts}}
  end

  @doc false
  # What is wrong with the form of a `:tenant_opts` value, or `nil`. Holds no
  # value from it.
  @spec tenant_opts_problem(term()) :: String.t() | nil
  def tenant_opts_problem(tenant_opts) when is_function(tenant_opts) do
    info = Function.info(tenant_opts)

    cond do
      info[:type] != :external ->
        "`:tenant_opts` is an anonymous function, which a release cannot write to its " <>
          "configuration file; give a named capture, `&MyApp.Storage.opts/1`, " <>
          "or `{module, function, extra_args}`"

      info[:arity] != 1 ->
        "`:tenant_opts` is a function of arity #{info[:arity]}; it takes the tenant only"

      true ->
        nil
    end
  end

  def tenant_opts_problem({module, function, args})
      when is_atom(module) and is_atom(function) and is_list(args),
      do: nil

  def tenant_opts_problem(_tenant_opts),
    do: "`:tenant_opts` is not a named capture of arity 1 or `{module, function, extra_args}`"

  @doc """
  The service `name` for a composite service, such as
  `AshStorage.Service.Mirror`, that calls other services by name: the module
  and a context for it, which is `ctx` with `service` and `service_opts`
  replaced and `state` set to `nil`, for the composite to fill in with the
  child's part of its state. The name is resolved on `ctx.blob_resource`,
  with the tenant found as for the composite itself, so a child with
  `:tenant_opts` gets the same tenant.

  The child's context remembers the names it was reached through, in
  `parents`. A name that is already one of them, or the name of the
  composite itself, is refused with `AshStorage.Error.Invalid`, whose reason is
  `{:service_cycle, name}`: services that name each other would otherwise
  call each other without end.
  """
  @spec child(Context.t(), name()) ::
          {:ok, {module(), Context.t()}} | {:error, UnknownService.t() | Invalid.t()}
  def child(%Context{blob_resource: nil}, name),
    do: {:error, %UnknownService{blob_resource: nil, name: name, reason: :not_declared}}

  def child(%Context{blob_resource: blob_resource} = ctx, name) when is_atom(name) do
    tenant = fn -> ctx.tenant || (ctx.blob && blob_tenant(blob_resource, ctx.blob)) end
    parents = if ctx.service, do: [ctx.service | ctx.parents], else: ctx.parents

    if name in parents do
      {:error,
       %Invalid{
         service: ctx.service,
         operation: :resolve,
         reason: {:service_cycle, Atom.to_string(name)}
       }}
    else
      with {:ok, {module, opts}} <- resolve(blob_resource, name, tenant) do
        {:ok, {module, %{ctx | service: name, service_opts: opts, state: nil, parents: parents}}}
      end
    end
  end

  @doc false
  # The tenant of a blob a call gives none for: the one it was read or
  # created in, else under attribute multitenancy its tenant attribute
  @spec blob_tenant(Ash.Resource.t(), struct()) :: term()
  def blob_tenant(blob_resource, blob) do
    case blob.__metadata__ do
      %{tenant: tenant} when not is_nil(tenant) -> tenant
      _ -> attribute_tenant(blob_resource, blob)
    end
  end

  defp attribute_tenant(blob_resource, blob) do
    with :attribute <- Ash.Resource.Info.multitenancy_strategy(blob_resource),
         attribute when not is_nil(attribute) <-
           Ash.Resource.Info.multitenancy_attribute(blob_resource),
         value when not is_nil(value) <- Map.get(blob, attribute) do
      {module, function, args} =
        Ash.Resource.Info.multitenancy_tenant_from_attribute(blob_resource)

      apply(module, function, [value | args])
    else
      _ -> nil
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
    list, or whose module cannot be loaded;
  - a module that does not export `capabilities/1` or `head/2`, whose
    `capabilities/1` does not return a list, that grants a capability
    outside those `AshStorage.Service` lists, or grants `:direct_upload`
    without `direct_upload/3` or `:url` without `url/3`; the capabilities
    are read once, with the options the definition fixes;
  - `:tenant_opts` that is not a named capture of arity 1 or `{module,
    function, extra_args}`, whose function is not exported, or on a blob
    resource without multitenancy;
  - an `AshStorage.Service.Mirror` whose children are not declared, name
    the Mirror itself, are Mirrors, or are named twice;
  - `:mirrors` or `:services` on a service that is not a Mirror, which
    would ignore them;
  - `:read_pool_size` or `:read_pool_timeout` of an `AshStorage.Service.S3`
    or an `AshStorage.Service.AzureBlob` that is not a positive integer;
  - what a service's `c:AshStorage.Service.validate_options/2` reports, or
    that it raised or returned something it may not.

  The message names the blob resources, the services and the modules, and
  holds no option value, beyond what a service puts in its messages. It
  returns `:ok` when there is no problem. It calls no other callback than
  `capabilities/1` and `validate_options/2`, and no `:tenant_opts`
  function, and opens no connection.

  A service that wraps another one by a name of its options passes when
  that name is not declared, or leads back to the wrapper, unless its
  `validate_options/2` checks the name. Such a service fails at its first
  use instead, with the error of `child/2`.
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

    effective =
      Map.new(declared, fn service ->
        case List.keyfind(config, service.name, 0) do
          {_name, definition} -> {service.name, definition}
          nil -> {service.name, service.definition}
        end
      end)

    well_formed = Map.new(effective, fn {name, value} -> {name, well_formed(value)} end)

    definitions =
      Enum.flat_map(declared, fn service ->
        case Map.fetch!(effective, service.name) do
          nil -> [not_defined(blob_resource, service.name)]
          definition -> definition_problems(blob_resource, service.name, definition, well_formed)
        end
      end)

    mirrors =
      Enum.flat_map(declared, fn service ->
        case Map.fetch!(effective, service.name) do
          {AshStorage.Service.Mirror, opts} when is_list(opts) ->
            module_of = fn child ->
              case Map.get(effective, child) do
                {module, _opts} -> module
                _ -> nil
              end
            end

            service.name
            |> AshStorage.Service.Mirror.problems(opts, Map.keys(effective), module_of)
            |> Enum.map(&"#{inspect(blob_resource)}: #{&1}")

          _ ->
            []
        end
      end)

    config_problems ++ undeclared ++ definitions ++ mirrors
  end

  # A definition a service can be given, or `nil`
  defp well_formed({module, opts} = definition) when is_atom(module) and is_list(opts),
    do: if(Keyword.keyword?(opts), do: definition)

  defp well_formed(_definition), do: nil

  defp not_defined(blob_resource, name) do
    where =
      case otp_app(blob_resource) do
        nil -> "the blob resource has no `otp_app`"
        otp_app -> "and `config #{inspect(otp_app)}, #{inspect(blob_resource)}` has no definition"
      end

    "#{inspect(blob_resource)}: #{inspect(name)} is declared without a definition, " <> where
  end

  defp definition_problems(blob_resource, name, {module, opts}, definitions)
       when is_atom(module) and is_list(opts) do
    cond do
      not Keyword.keyword?(opts) ->
        ["#{inspect(blob_resource)}: the options of #{inspect(name)} are not a keyword list"]

      not Code.ensure_loaded?(module) ->
        [
          "#{inspect(blob_resource)}: #{inspect(name)} names #{inspect(module)}, which cannot be loaded"
        ]

      true ->
        tenant_opts =
          if Keyword.has_key?(opts, :tenant_opts),
            do: tenant_opts_problems(blob_resource, name, Keyword.get(opts, :tenant_opts)),
            else: []

        stray =
          AshStorage.Service.Mirror.stray_option_problems(name, module, opts) ++
            removed_option_problems(name, module, opts) ++
            read_pool_problems(name, module, opts) ++
            option_problems(blob_resource, name, {module, opts}, definitions)

        stray = Enum.map(stray, &"#{inspect(blob_resource)}: #{&1}")

        module_problems(blob_resource, name, module, opts) ++ tenant_opts ++ stray
    end
  end

  defp definition_problems(blob_resource, name, _definition, _definitions) do
    ["#{inspect(blob_resource)}: #{inspect(name)} is not defined as a `{module, options}` tuple"]
  end

  @doc false
  # What the service's `validate_options/2` says is wrong with its options,
  # after the service's name; nothing for a service without the callback, or
  # whose module cannot be loaded. What it does wrong is reported without
  # the value or the message, which can show an option.
  @spec option_problems(Ash.Resource.t(), name(), definition(), %{name() => definition() | nil}) ::
          [String.t()]
  def option_problems(blob_resource, name, {module, opts}, definitions) do
    if Code.ensure_loaded?(module) and function_exported?(module, :validate_options, 2) do
      ctx = boot_context(blob_resource, name, opts)

      case validate_options(module, ctx, definitions) do
        {:ok, messages} -> Enum.map(messages, &"#{inspect(name)} #{&1}")
        {:failed, how} -> ["#{inspect(name)} names #{inspect(module)}, whose #{how}"]
      end
    else
      []
    end
  end

  defp validate_options(module, ctx, definitions) do
    case module.validate_options(ctx, definitions) do
      :ok ->
        {:ok, []}

      {:error, message} when is_binary(message) ->
        {:ok, [message]}

      {:error, [_ | _] = messages} ->
        if Enum.all?(messages, &is_binary/1), do: {:ok, messages}, else: unexpected_result()

      _ ->
        unexpected_result()
    end
  rescue
    exception -> {:failed, "validate_options/2 raised #{inspect(exception.__struct__)}"}
  catch
    :exit, _reason -> {:failed, "validate_options/2 exited"}
    :throw, _value -> {:failed, "validate_options/2 threw a value"}
  end

  defp unexpected_result do
    {:failed,
     "validate_options/2 returned neither :ok nor {:error, message} with a string " <>
       "or a list of strings"}
  end

  # The context a service is asked about its options with: no blob, actor or
  # tenant
  defp boot_context(blob_resource, name, opts) do
    Context.new(Keyword.delete(opts, :tenant_opts), service: name, blob_resource: blob_resource)
  end

  # The options a bundled service no longer reads, and why
  @removed_options %{
    AshStorage.Service.S3 => [
      decode_body: "a read always gets the stored bytes",
      content_type: "a direct upload's target is signed for the content type the upload declares",
      max_size:
        "a direct upload's target is signed for the size the upload declares, " <>
          "which the attachment's `max_size` limits"
    ],
    AshStorage.Service.AzureBlob => [
      decode_body: "a read always gets the stored bytes",
      direct_upload_expires_in:
        "a direct upload's target lives as long as `:upload_expires_in` of " <>
          "`AshStorage.Operations.prepare_direct_upload/3` says, 900 seconds by default"
    ]
  }

  @doc false
  # An option a bundled service no longer reads, which would be ignored
  @spec removed_option_problems(atom(), module(), keyword()) :: [String.t()]
  def removed_option_problems(name, module, opts) do
    for {option, reason} <- Map.get(@removed_options, module, []),
        Keyword.has_key?(opts, option) do
      "#{inspect(name)} is defined with `#{inspect(option)}`, which #{inspect(module)} " <>
        "no longer reads: #{reason}. Remove the option."
    end
  end

  # The bundled services that read on a pool of `:read_pool_size`
  @read_pool_services [AshStorage.Service.S3, AshStorage.Service.AzureBlob]

  @doc false
  # A read pool option of a bundled service that is not a positive integer.
  # A value from `:tenant_opts` is checked at the read.
  @spec read_pool_problems(atom(), module(), keyword()) :: [String.t()]
  def read_pool_problems(name, module, opts) do
    for option <- [:read_pool_size, :read_pool_timeout],
        module in @read_pool_services,
        {:ok, value} <- [Keyword.fetch(opts, option)],
        not (is_integer(value) and value > 0) do
      "#{inspect(name)} is defined with `#{inspect(option)}` that is not a positive integer"
    end
  end

  # What is wrong with a service module: no `capabilities/1` or `head/2`, a
  # `capabilities/1` that does not return a list, a capability
  # outside the closed set, or one granted without its callback. The
  # capabilities are read once, with the options the definition fixes.
  defp module_problems(blob_resource, name, module, opts) do
    where = "#{inspect(blob_resource)}: #{inspect(name)} names #{inspect(module)}"

    cond do
      not function_exported?(module, :capabilities, 1) ->
        ["#{where}, which does not export capabilities/1; see AshStorage.Service"]

      not function_exported?(module, :head, 2) ->
        ["#{where}, which does not export head/2; see AshStorage.Service"]

      true ->
        capability_problems(blob_resource, name, module, opts, where)
    end
  end

  defp capability_problems(blob_resource, name, module, opts, where) do
    case module.capabilities(boot_context(blob_resource, name, opts)) do
      granted when is_list(granted) -> grant_problems(where, module, granted)
      other -> ["#{where}, whose capabilities/1 returned #{inspect(other)}, not a list"]
    end
  end

  defp grant_problems(where, module, granted) do
    known = AshStorage.Service.known_capabilities()

    unknown =
      case Enum.reject(granted, &(&1 in known)) do
        [] ->
          []

        names ->
          [
            "#{where}, whose capabilities/1 grants #{Enum.map_join(names, ", ", &inspect/1)}, " <>
              "which is not a capability; the capabilities are " <>
              Enum.map_join(known, ", ", &inspect/1)
          ]
      end

    missing =
      for {capability, function, arity} <- [{:direct_upload, :direct_upload, 3}, {:url, :url, 3}],
          capability in granted,
          not function_exported?(module, function, arity),
          do: "#{where}, which grants #{inspect(capability)} without #{function}/#{arity}"

    unknown ++ missing
  end

  defp tenant_opts_problems(blob_resource, name, tenant_opts) do
    where = "#{inspect(blob_resource)}: #{inspect(name)}"

    cond do
      is_nil(Ash.Resource.Info.multitenancy_strategy(blob_resource)) ->
        [
          "#{where} takes options from the tenant, and the blob resource has no " <>
            "multitenancy, so its rows carry no tenant"
        ]

      problem = tenant_opts_problem(tenant_opts) ->
        ["#{where}: " <> problem]

      not exported?(tenant_opts) ->
        ["#{where}: the function of `:tenant_opts` is not exported"]

      true ->
        []
    end
  end

  defp exported?(fun) when is_function(fun) do
    info = Function.info(fun)
    Code.ensure_loaded?(info[:module]) and function_exported?(info[:module], info[:name], 1)
  end

  defp exported?({module, function, args}),
    do: Code.ensure_loaded?(module) and function_exported?(module, function, length(args) + 1)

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
