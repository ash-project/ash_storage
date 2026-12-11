defmodule AshStorage.BlobResource.Transformers.SetupBlob do
  @moduledoc false
  use Spark.Dsl.Transformer

  require Ash.Expr

  alias AshStorage.Transformers.InternalActions

  # The actions this transformer generates
  @generated_actions [
    :create_blob,
    :read_blobs,
    :destroy_blob,
    :update_blob,
    :mark_for_purge,
    :complete_analysis,
    :create_variant,
    :run_pending_analyzers,
    :generate_variant,
    :purge_blob,
    :sweep_blob
  ]

  @doc false
  def generated_actions, do: @generated_actions

  # The generated actions AshOban triggers run
  @trigger_actions [
    :run_pending_analyzers,
    :generate_variant,
    :purge_blob,
    :sweep_blob
  ]

  @before_transformers [
    Ash.Resource.Transformers.DefaultAccept,
    Ash.Resource.Transformers.SetTypes,
    Ash.Resource.Transformers.SetRelationshipSource
  ]

  def before?(transformer) when transformer in @before_transformers, do: true

  def before?(AshOban.Transformers.SetDefaults), do: true
  def before?(AshOban.Transformers.DefineSchedulers), do: true
  def before?(AshOban.Transformers.DefineActionWorkers), do: true
  def before?(_), do: false

  def transform(dsl_state) do
    with :ok <- InternalActions.check_names(dsl_state, @generated_actions, "a blob"),
         :ok <- InternalActions.check_triggers(dsl_state, @trigger_actions, [:read_blobs]),
         :ok <- InternalActions.check_trigger_names(dsl_state, @trigger_actions),
         :ok <- InternalActions.check_where(dsl_state),
         :ok <- InternalActions.check_reference(dsl_state, :source_blob, "variants"),
         {:ok, key} <- InternalActions.blob_key(dsl_state),
         {:ok, dsl_state} <-
           dsl_state
           |> add_attributes(key)
           |> add_identities()
           |> add_relationships(key)
           |> add_calculations(key)
           |> add_variant_due()
           |> add_actions() do
      InternalActions.add_fallback_read(dsl_state, "a blob")
    end
  end

  # What a reader may see and an action of the user's may change. The rest is
  # the library's bookkeeping: private, so API layers do not expose it, and set
  # only by `AshStorage.Pipeline.Rows`.
  defp add_attributes(dsl_state, key) do
    public = [public?: true, writable?: true]
    read_only = [public?: true, writable?: false]
    internal = [public?: false, writable?: false]

    attrs = [
      {:key, :string, [allow_nil?: false] ++ internal},
      {:filename, :string, [allow_nil?: false] ++ public},
      {:content_type, :string, [allow_nil?: true] ++ read_only},
      {:byte_size, :integer, [allow_nil?: true] ++ read_only},
      {:checksum, :string, [allow_nil?: true] ++ internal},
      # the name of the service, as the blob resource declares it
      {:service_name, :string, [allow_nil?: false] ++ internal},
      {:service_opts, :map, [allow_nil?: true, default: %{}] ++ internal},
      {:metadata, :map, [allow_nil?: true, default: %{}] ++ public},
      # what the analyzers found, by analyzer name, and on a variant's row
      # what its transform returned, under "transform"
      {:analysis, :map, [allow_nil?: false, default: %{}] ++ read_only},
      # the library's bookkeeping on the blob (`AshStorage.Pipeline.State`)
      {:ash_storage, :map, [allow_nil?: false, default: %{}] ++ internal},
      # Where the blob is in its life: `:pending` while an attach uploads its
      # file or a direct upload has not been confirmed, `:stored` once its file
      # is in the service, `:purging`
      # once a purge job is to remove it. The default makes existing rows
      # `:stored` when the column is added.
      {:state, :atom,
       [
         allow_nil?: false,
         default: :stored,
         constraints: [one_of: [:pending, :stored, :purging]]
       ] ++ internal},
      {:pending_analyzers, :boolean, [allow_nil?: false, default: false] ++ internal},
      # a reference to the source blob takes the type of its primary key
      {:variant_of_blob_id, key.type,
       [allow_nil?: true, constraints: key.constraints] ++ internal},
      {:variant_name, :string, [allow_nil?: true] ++ internal},
      {:variant_digest, :string, [allow_nil?: true] ++ internal},
      # Where a variant's row is in its generation; `nil` on a source blob.
      # Until a variant row is marked for purge, it is `:stored` when it is
      # `:ready`, and `:pending` otherwise.
      {:variant_status, :atom,
       [
         allow_nil?: true,
         constraints: [one_of: [:pending, :processing, :ready, :failed, :not_applicable]]
       ] ++ internal}
    ]

    with {:ok, dsl_state} <-
           Enum.reduce(attrs, {:ok, dsl_state}, fn {name, type, opts}, {:ok, dsl_state} ->
             Ash.Resource.Builder.add_new_attribute(dsl_state, name, type, opts)
           end),
         {:ok, dsl_state} <-
           Ash.Resource.Builder.add_new_create_timestamp(dsl_state, :inserted_at, internal) do
      Ash.Resource.Builder.add_new_update_timestamp(dsl_state, :updated_at, internal)
    end
  end

  # A key names one file on a service, and a source blob has one variant per
  # name and definition
  defp add_identities({:ok, dsl_state}) do
    with {:ok, dsl_state} <-
           Ash.Resource.Builder.add_new_identity(
             dsl_state,
             :unique_key,
             [:service_name, :key],
             InternalActions.identity_opts(dsl_state,
               message: InternalActions.key_message(),
               field_names: [:key]
             )
           ) do
      Ash.Resource.Builder.add_new_identity(
        dsl_state,
        :unique_variant,
        [:variant_of_blob_id, :variant_name, :variant_digest],
        InternalActions.identity_opts(dsl_state, [])
      )
    end
  end

  defp add_identities({:error, error}), do: {:error, error}

  defp add_relationships({:ok, dsl_state}, key) do
    blob_resource = Spark.Dsl.Extension.get_persisted(dsl_state, :module)

    with {:ok, dsl_state} <-
           Ash.Resource.Builder.add_relationship(
             dsl_state,
             :belongs_to,
             :source_blob,
             blob_resource,
             source_attribute: :variant_of_blob_id,
             destination_attribute: key.name,
             define_attribute?: false,
             read_action: :read_blobs,
             public?: true
           ) do
      add_variant_relationships(dsl_state, blob_resource, key)
    end
  end

  defp add_relationships({:error, error}, _), do: {:error, error}

  # A reader sees the variants that are ready; the purge of a source removes
  # every variant row, whatever its status
  defp add_variant_relationships(dsl_state, blob_resource, key) do
    with {:ok, dsl_state} <-
           Ash.Resource.Builder.add_relationship(
             dsl_state,
             :has_many,
             :variants,
             blob_resource,
             source_attribute: key.name,
             destination_attribute: :variant_of_blob_id,
             read_action: :read_blobs,
             filters: [%Ash.Resource.Dsl.Filter{filter: Ash.Expr.expr(variant_status == :ready)}],
             public?: true
           ) do
      Ash.Resource.Builder.add_relationship(
        dsl_state,
        :has_many,
        :all_variants,
        blob_resource,
        source_attribute: key.name,
        destination_attribute: :variant_of_blob_id,
        read_action: :read_blobs,
        public?: false
      )
    end
  end

  defp add_calculations({:ok, dsl_state}, key) do
    with {:ok, dsl_state} <-
           Ash.Resource.Builder.add_calculation(
             dsl_state,
             :parsed_service_opts,
             :term,
             AshStorage.BlobResource.Calculations.ParsedServiceOpts,
             public?: false,
             filterable?: false,
             sortable?: false
           ) do
      # used in a filter the calculation's context has no resource, so its
      # options carry what it needs
      Ash.Resource.Builder.add_calculation(
        dsl_state,
        :sweepable,
        :boolean,
        {AshStorage.BlobResource.Calculations.Sweepable,
         resource: Spark.Dsl.Transformer.get_persisted(dsl_state, :module),
         key: key.name,
         grace_period:
           Spark.Dsl.Transformer.get_option(dsl_state, [:blob], :grace_period, {48, :hour})},
        public?: false
      )
    end
  end

  defp add_calculations({:error, error}, _key), do: {:error, error}

  # The variant rows a job has to generate: pending, or claimed longer ago
  # than the `variant_timeout`
  defp add_variant_due({:ok, dsl_state}) do
    {amount, unit} =
      Spark.Dsl.Transformer.get_option(dsl_state, [:blob], :variant_timeout, {15, :minute})

    Ash.Resource.Builder.add_calculation(
      dsl_state,
      :variant_due,
      :boolean,
      {Ash.Resource.Calculation.Expression,
       expr:
         Ash.Expr.expr(
           variant_status == :pending or
             (variant_status == :processing and updated_at < ago(^amount, ^unit))
         )},
      public?: false
    )
  end

  defp add_variant_due({:error, error}), do: {:error, error}

  defp add_actions({:ok, dsl_state}) do
    with {:ok, dsl_state} <-
           Ash.Resource.Builder.add_action(dsl_state, :create, :create_blob, accept: []),
         # keyset pagination for the AshOban triggers that read through it
         {:ok, pagination} <-
           Ash.Resource.Builder.build_pagination(keyset?: true, required?: false),
         {:ok, dsl_state} <-
           Ash.Resource.Builder.add_action(dsl_state, :read, :read_blobs, pagination: pagination),
         {:ok, dsl_state} <-
           Ash.Resource.Builder.add_action(dsl_state, :destroy, :destroy_blob,
             atomic_upgrade_with: :read_blobs
           ),
         {:ok, dsl_state} <-
           Ash.Resource.Builder.add_action(dsl_state, :update, :update_blob,
             accept: [],
             require_atomic?: require_atomic?(dsl_state),
             atomic_upgrade_with: :read_blobs
           ),
         {:ok, dsl_state} <-
           Ash.Resource.Builder.add_action(dsl_state, :update, :mark_for_purge,
             accept: [],
             require_atomic?: require_atomic?(dsl_state),
             atomic_upgrade_with: :read_blobs
           ),
         {:ok, dsl_state} <- add_complete_analysis_action(dsl_state),
         {:ok, dsl_state} <- add_run_pending_analyzers_action(dsl_state),
         {:ok, dsl_state} <- add_create_variant_action(dsl_state),
         {:ok, dsl_state} <- add_generate_variant_action(dsl_state) do
      {:ok, purge_change} =
        Ash.Resource.Builder.build_action_change(AshStorage.BlobResource.Changes.PurgeFile)

      {:ok, sweep_change} =
        Ash.Resource.Builder.build_action_change(AshStorage.BlobResource.Changes.Sweep)

      with {:ok, dsl_state} <-
             Ash.Resource.Builder.add_action(dsl_state, :destroy, :purge_blob,
               changes: [purge_change],
               require_atomic?: false,
               atomic_upgrade_with: :read_blobs
             ) do
        Ash.Resource.Builder.add_action(dsl_state, :update, :sweep_blob,
          accept: [],
          changes: [sweep_change],
          require_atomic?: false,
          atomic_upgrade_with: :read_blobs
        )
      end
    end
  end

  defp add_actions({:error, error}), do: {:error, error}

  # Where the identities are checked in a `before_action` hook, an update
  # cannot be atomic; elsewhere these updates are
  defp require_atomic?(dsl_state), do: not InternalActions.pre_check?(dsl_state)

  # Reads the row again under its lock and writes the analyzer's entry, so it
  # is not atomic
  defp add_complete_analysis_action(dsl_state) do
    {:ok, analyzer_arg} =
      Ash.Resource.Builder.build_action_argument(:analyzer, :string, allow_nil?: false)

    {:ok, status_arg} =
      Ash.Resource.Builder.build_action_argument(:status, :string, allow_nil?: false)

    {:ok, result_arg} =
      Ash.Resource.Builder.build_action_argument(:result, :map, default: %{})

    {:ok, error_arg} =
      Ash.Resource.Builder.build_action_argument(:error, :string, allow_nil?: true)

    {:ok, complete_change} =
      Ash.Resource.Builder.build_action_change(AshStorage.BlobResource.Changes.CompleteAnalysis)

    Ash.Resource.Builder.add_action(dsl_state, :update, :complete_analysis,
      accept: [],
      arguments: [analyzer_arg, status_arg, result_arg, error_arg],
      changes: [complete_change],
      require_atomic?: false,
      atomic_upgrade_with: :read_blobs
    )
  end

  defp add_create_variant_action(dsl_state) do
    Ash.Resource.Builder.add_action(dsl_state, :create, :create_variant, accept: [])
  end

  defp add_generate_variant_action(dsl_state) do
    {:ok, change} =
      Ash.Resource.Builder.build_action_change(AshStorage.BlobResource.Changes.GenerateVariant)

    # Without a transaction: the claim and the end of the claim are short
    # writes of their own, and the download, the transform and the upload
    # hold no lock
    Ash.Resource.Builder.add_action(dsl_state, :update, :generate_variant,
      accept: [],
      transaction?: false,
      require_atomic?: false,
      changes: [change],
      atomic_upgrade_with: :read_blobs
    )
  end

  defp add_run_pending_analyzers_action(dsl_state) do
    {:ok, change} =
      Ash.Resource.Builder.build_action_change(
        AshStorage.BlobResource.Changes.RunPendingAnalyzers
      )

    # Without a transaction: the download and the analyzers run without
    # holding the blob's row, and each outcome is a short write of its own
    # that a later failure does not roll back
    Ash.Resource.Builder.add_action(dsl_state, :update, :run_pending_analyzers,
      accept: [],
      transaction?: false,
      require_atomic?: false,
      changes: [change],
      atomic_upgrade_with: :read_blobs
    )
  end
end
