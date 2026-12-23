defmodule AshStorage.BlobResource do
  @moduledoc """
  A Spark extension for configuring a blob resource.

  Apply this extension to a resource that will store blob (file) metadata.
  The transformer will add the required attributes and actions.

  ## Usage

      defmodule MyApp.Storage.Blob do
        use Ash.Resource,
          domain: MyApp.Storage,
          data_layer: AshPostgres.DataLayer,
          extensions: [AshStorage.BlobResource]

        postgres do
          table "storage_blobs"
          repo MyApp.Repo
        end
      end

  The resource needs exactly one primary key attribute, of any name and type;
  every reference to a blob (`variant_of_blob_id`, an attachment's `blob_id`,
  the `blob_id` argument of `detach_<name>` and `purge_<name>`) takes its type.

  The extension adds:

  - the attributes `filename` and `metadata`, public and writable;
    `content_type`, `byte_size` and `analysis`, public; and the library's bookkeeping,
    private and not writable: `key`, `checksum`, `service_name`,
    `ash_storage`, `state`, `pending_analyzers`,
    `inserted_at`, `updated_at`, `variant_of_blob_id`,
    `variant_name`, `variant_digest` and `variant_status`;
  - the identities `:unique_key` and `:unique_variant`;
  - the public relationships `source_blob` and `variants`, which holds the
    variants whose `variant_status` is `:ready`, and the private
    `all_variants`, which holds every variant row;
  - the private calculation `sweepable`, true for a source blob that is not
    `:purging`, whose `updated_at` is older than the `grace_period`, and that
    no attachment row references;
  - the private calculation `variant_due`, true for a variant row that is
    `:pending`, or `:processing` with an `updated_at` older than the
    `variant_timeout`: a variant no call is generating;
  - the actions below, and a primary `:read` when the resource declares none.

  [Database](database.md) describes each attribute and identity, the primary
  `:read`, and what differs on a data layer without unique indexes (ETS,
  Mnesia). For policies on a blob resource, see
  [Authorization and multitenancy](authorization.md).

  The following actions are added. AshStorage calls them itself; call
  `AshStorage.Operations` and the host's actions instead. They accept no
  input: the library sets the attributes itself. A resource that declares an
  action under one of these names does not compile.

  - `:create_blob` (create)
  - `:read_blobs` (read) - with optional keyset pagination; the read
    action the AshOban triggers below should name
  - `:destroy_blob` (destroy)
  - `:update_blob` (update)
  - `:mark_for_purge` (update) - moves the blob to `:purging`
  - `:complete_analysis` (update) - records one analyzer's outcome; see
    below
  - `:create_variant` (create)
  - `:run_pending_analyzers` (update) - runs the `analyze: :oban`
    analyzers
  - `:generate_variant` (update) - generates the variant of the variant row
    it runs on, a `generate: :oban` variant's, with the module and options
    its declaration has when it runs. It runs without a transaction
  - `:purge_blob` (destroy) - destroys the blob's variants and then the
    record, and deletes their files from storage. It refuses a blob that an
    attachment row still references, and puts such a blob back to `:stored`
    if it was `:purging`
  - `:sweep_blob` (update) - marks the blob for purge if it is still
    `sweepable` when the action runs, whoever chose it, and otherwise
    leaves it as it is

  None of them is primary. Declare create, update and destroy actions as you
  need them.

  ## Services

  The `services` section declares the storage services of the blob
  resource, each under a name, and may define them; the application's
  configuration can define them too:

      services do
        service :local, {AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}
        service :primary
      end

  See `AshStorage.Services`.

  ## `:complete_analysis`

  The library runs `:complete_analysis` once for each analyzer each time the
  analyzer runs on a blob, whatever its outcome: eagerly in the attach that
  records the analyzer, in the `:run_pending_analyzers` job for
  `analyze: :oban`, and in `AshStorage.Operations.run_analyzer/3` for any
  analyzer. It also runs for an analyzer the blob's attachments no longer
  declare, to mark it `"stale"`. A notifier on the blob resource sees each
  outcome there; match on the action's name. A change in the blob
  resource's `changes` block applies to the generated actions too, and the
  atomic ones among them, such as `:update_blob` and `:mark_for_purge`, then
  fail unless the change implements `atomic/3`. The action's arguments:

  - `analyzer` - the analyzer's name, as text, such as `"dimensions"`;
  - `status` - `"complete"`, `"error"`, `"skipped"` (the analyzer does not
    accept the blob's content type) or `"stale"`;
  - `result` - the map the analyzer returned, stored with string keys under
    the analyzer's name in `analysis`; `%{}` unless the status is
    `"complete"`;
  - `error` - for `"error"`, the reason as text, at most 500 characters;
    otherwise `nil`.

  The action reads the blob's row again under the lock on it, in its
  transaction, and writes the analyzer's entry from that row, so outcomes
  recorded at the same time do not undo each other. It is not atomic. An
  `analyzer` the blob has no entry for is an `Ash.Error.Changes.InvalidArgument`
  and writes nothing. Each outcome is written separately: the
  `:run_pending_analyzers` action has no transaction, so an outcome recorded
  before a later analyzer fails stays.

  Its notification is Ash's, as for any action. The job sends it once the
  outcome is written. When the attach or `run_analyzer/3` runs inside a
  transaction, an action's of yours or one opened with `Ash.transact/3`,
  Ash holds it until that transaction commits and drops it if it rolls
  back; inside `Repo.transaction/1`, or another transaction not opened
  through Ash, it is not sent and Ash logs it as missed.

  A blob resource can have any number of attachment resources. It finds them
  through a module each of them defines (see `AshStorage.AttachmentResource`),
  so nothing about them is declared here, and a blob is kept while a row of
  any of them still references it.

  ## AshOban integration

  To enable async file purging, add `AshOban` to your blob resource's extensions
  and define a trigger named `:purge_blob` that runs the `:purge_blob` action:

      defmodule MyApp.Storage.Blob do
        use Ash.Resource,
          extensions: [AshStorage.BlobResource, AshOban]

        oban do
          triggers do
            trigger :purge_blob do
              action :purge_blob
              read_action :read_blobs
              where expr(state == :purging)
              scheduler_cron "* * * * *"
              max_attempts 3
            end
          end
        end
      end

  AshStorage enqueues its jobs on the triggers named `:purge_blob`,
  `:run_pending_analyzers` and `:generate_variant`. It enqueues none on a
  trigger named `:sweep_blob`, which runs on the schedule you give it (see
  below). Each of the four must run the action of its name: a trigger with
  one of these names that runs another action does not compile, and neither
  does one named `:run_pending_variants` or running it, which
  `:generate_variant` replaced.
  A trigger's `where` picks the blobs its job is for: `state == :purging`
  for `:purge_blob`, `pending_analyzers == true` for
  `:run_pending_analyzers`, `variant_due` for `:generate_variant` and
  `sweepable` for `:sweep_blob`. The `:purge_blob` action purges any blob it
  is given that no attachment row references, so the `where` of the
  `:purge_blob` trigger is required: without it the trigger's scheduler
  would purge every unattached blob, and the resource does not compile. The
  `where` of the `:sweep_blob` and `:generate_variant` triggers is required
  too, or their schedulers would enqueue a job for every blob. Other
  triggers on these actions, under other names, are the application's:
  AshStorage does not enqueue on them.

  To sweep unattached blobs on a schedule rather than through
  `AshStorage.Operations.sweep/2`, add a trigger named `:sweep_blob`. Its job
  marks the blob, and the `:purge_blob` trigger's job, or the action itself
  without that trigger, purges it:

      trigger :sweep_blob do
        action :sweep_blob
        read_action :read_blobs
        where expr(sweepable)
        scheduler_cron "0 * * * *"
      end

  `read_action :read_blobs` is optional: without it a trigger reads through
  the primary read, which works for the fallback `:read` and for
  `defaults [:read]`, but fails to compile once you declare a primary read
  without keyset pagination, and skips the blobs that read filters out. A
  `read_action` that names no read action of the resource does not compile.

  A blob that loses its last attachment row, through `purge_<name>`, a
  replacement or a `dependent: :purge` host destroy, is marked for purge
  (`state: :purging`) in that action. With the `:purge_blob` trigger its job
  is enqueued there, and the job runs `:purge_blob`, which removes the blob's
  variants first and then the blob, with their files. Without the trigger
  the action runs `:purge_blob` itself once its transaction has ended;
  inside a transaction the caller opened it
  leaves the blob `:purging`.

  `AshStorage.Operations.purge_marked/2` purges the `:purging` blobs no job
  took care of, with or without the trigger. It and the job use the service
  the blob's row names.

  A blob that no attachment row references and that was never marked, such
  as a detached blob or a direct upload that was never attached, is kept
  until `AshStorage.Operations.sweep/2` purges it, once its `updated_at` is
  older than the `grace_period`. See
  [Purging and cleanup](purging-and-cleanup.md).

  ## Signed blob ids

  A signed blob id names one blob for one attachment of one host resource,
  and expires. `AshStorage.Operations.sign_blob_id/4` issues one. The blob
  resource's `signing_secret` signs it, so a blob resource that hands out
  signed ids needs one:

      blob do
        signing_secret fn -> Application.fetch_env!(:my_app, :blob_signing_secret) end
      end
  """

  @blob %Spark.Dsl.Section{
    name: :blob,
    describe: "Configuration for the blob resource.",
    schema: [
      grace_period: [
        type: {:tuple, [:pos_integer, {:one_of, [:second, :minute, :hour, :day, :week]}]},
        default: {48, :hour},
        doc: """
        How long a blob that no attachment row references is kept, counted
        from its `updated_at`, before `AshStorage.Operations.sweep/2` and the
        `:sweep_blob` action purge it. It has to outlast the upload URLs a
        direct upload hands out and the attach that follows them. It is also
        the longest a signed blob id can be valid.
        """
      ],
      variant_timeout: [
        type: {:tuple, [:pos_integer, {:one_of, [:second, :minute, :hour, :day, :week]}]},
        default: {15, :minute},
        doc: """
        How long a variant's generation may take. A call that generates a
        variant claims its row for this long; once it has passed without the
        variant being ready, another call may take the row over and generate
        it again, and the first call's file is discarded. A call whose
        process dies releases its claim at once; the timeout is for a release
        that fails, and for a node that stops. It is also how long a failed
        variant waits before a request to its URL tries it again. Make it longer
        than the slowest transform.
        """
      ],
      signing_secret: [
        type: {:custom, __MODULE__, :validate_signing_secret, []},
        doc: """
        The secret that signs the blob ids issued for this resource's blobs
        (see `AshStorage.Operations.sign_blob_id/4`), and verifies them.

        A non-empty string; a non-empty list of them, which signs with the
        first and verifies with any, for rotating the secret; or a
        zero-arity function or an `{module, function, args}` tuple that
        returns one of the two, called each time an id is signed or verified.
        A string written here ends up in the compiled module, so read the
        secret from the environment or the application's configuration
        through a function or a tuple instead.

        When rotating, a secret that no longer signs can be dropped from the
        list one `grace_period` later: no id lives longer than that. Use at
        least 32 random bytes, as for the `:secret` of a mount.

        It also signs the URLs of blobs served through the application, which
        `AshStorage.Plug.Blobs` verifies with it.
        """
      ],
      base_url: [
        type: {:custom, __MODULE__, :validate_base_url, []},
        doc: """
        Where `AshStorage.Plug.Blobs` is mounted: a path such as
        `"/storage/blobs"`, or an absolute URL such as
        `"https://files.example.com/blobs"`, without a trailing slash. The
        URLs of blobs served through the application start with it (see
        `serve_through` in the `storage` section and
        `AshStorage.Operations.blob_url/2`); the URL calculations of an
        attachment whose service makes no URLs return them too, with no
        `serve_through`. A `base_url` in the
        application's configuration for the blob resource,
        `config :my_app, MyApp.Storage.Blob, base_url: "..."`, wins over
        this one, so that the host can differ between environments.
        """
      ],
      app_url_lifetime: [
        type: {:tuple, [:pos_integer, {:one_of, [:second, :minute, :hour, :day, :week]}]},
        default: {1, :hour},
        doc: """
        How long a URL of a blob served through the application is valid
        when the call that makes it gives no `:expires_in` (see
        `AshStorage.Operations.blob_url/2`), and of every such URL that the
        URL calculations make. A mount of
        `AshStorage.Plug.Blobs` with `:max_lifetime_seconds` must allow at
        least this long. It does not change the URLs a service makes; those
        live as the service's options say.
        """
      ]
    ]
  }

  @service %Spark.Dsl.Entity{
    name: :service,
    args: [:name, {:optional, :definition}],
    identifier: :name,
    describe: """
    Declares a storage service under a name. Hosts name the service, and a
    blob's row stores the name of the service that holds its file.

    The definition is `{module, options}`. Leave it out to define the
    service in the application's configuration instead, under the blob
    resource's `otp_app`; a definition there replaces the one given here.
    """,
    examples: [
      ~s(service :local, {AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}),
      "service :primary"
    ],
    schema: AshStorage.ServiceDefinition.schema(),
    target: AshStorage.ServiceDefinition
  }

  @services %Spark.Dsl.Section{
    name: :services,
    describe: """
    The storage services of the blob resource, each under a name.

    ```elixir
    services do
      service :local, {AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}
      service :primary
    end
    ```

    A service declared without a definition is defined in the application's
    configuration, which needs `otp_app` on the blob resource:

    ```elixir
    config :my_app, MyApp.Storage.Blob,
      services: [
        primary: {AshStorage.Service.S3, bucket: "acme", region: "eu-west-1"}
      ]
    ```

    A definition in the configuration replaces the one in the section whole;
    the options of the two are not merged. The configuration is read each
    time a name is resolved, so `config/runtime.exs` can set it. See
    `AshStorage.Services`, and call `AshStorage.Services.validate!/1` when the
    application starts to find a name without a definition early.
    """,
    entities: [@service]
  }

  @doc false
  # Checks the form of `signing_secret` and never puts the value into the
  # message, which Spark prints in the compile error.
  def validate_signing_secret(value) when is_binary(value) and value != "", do: {:ok, value}

  def validate_signing_secret([_ | _] = value) do
    if Enum.all?(value, &(is_binary(&1) and &1 != "")),
      do: {:ok, value},
      else: signing_secret_error()
  end

  def validate_signing_secret(value) when is_function(value, 0), do: {:ok, value}

  def validate_signing_secret({module, function, args} = value)
      when is_atom(module) and is_atom(function) and is_list(args),
      do: {:ok, value}

  def validate_signing_secret(_value), do: signing_secret_error()

  @doc false
  # A path or an absolute http(s) URL, without a trailing slash, a query, a
  # fragment, whitespace, a control character or a backslash.
  def validate_base_url(value) when is_binary(value) do
    uri = URI.parse(value)

    valid? =
      String.valid?(value) and not String.ends_with?(value, "/") and
        not String.contains?(value, ["?", "#", "\\"]) and
        not String.match?(value, ~r/[\s\x00-\x1F\x7F]/u) and
        ((is_nil(uri.scheme) and String.starts_with?(value, "/") and
            not String.starts_with?(value, "//")) or
           (uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != ""))

    if valid?, do: {:ok, value}, else: base_url_error()
  end

  def validate_base_url(_value), do: base_url_error()

  defp base_url_error do
    {:error,
     "expected a path such as \"/storage/blobs\" or an absolute http or https URL, " <>
       "without a trailing slash, a query, a fragment, whitespace or a backslash"}
  end

  defp signing_secret_error do
    {:error,
     "expected a non-empty string, a non-empty list of non-empty strings, a zero-arity " <>
       "function or a {module, function, args} tuple"}
  end

  use Spark.Dsl.Extension,
    sections: [@blob, @services],
    transformers: [AshStorage.BlobResource.Transformers.SetupBlob],
    verifiers: [AshStorage.BlobResource.Verifiers.ValidateServices]
end
