defmodule AshStorage.BlobResource.Transformers.SetupBlob do
  @moduledoc false
  use Spark.Dsl.Transformer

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
    :run_pending_variants,
    :purge_blob
  ]

  # The generated actions AshOban triggers run
  @trigger_actions [
    :run_pending_analyzers,
    :run_pending_variants,
    :purge_blob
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
         :ok <- InternalActions.check_purge_where(dsl_state),
         {:ok, dsl_state} <-
           dsl_state
           |> add_attributes()
           |> add_relationships()
           |> add_calculations()
           |> add_actions() do
      InternalActions.add_fallback_read(dsl_state, "a blob")
    end
  end

  defp add_attributes(dsl_state) do
    attrs = [
      {:key, :string, allow_nil?: false, public?: true, writable?: true},
      {:filename, :string, allow_nil?: false, public?: true, writable?: true},
      {:content_type, :string, allow_nil?: true, public?: true, writable?: true},
      {:byte_size, :integer, allow_nil?: true, public?: true, writable?: true},
      {:checksum, :string, allow_nil?: true, public?: true, writable?: true},
      {:service_name, :atom, allow_nil?: false, public?: true, writable?: true},
      {:service_opts, :map, allow_nil?: true, public?: true, writable?: true, default: %{}},
      {:metadata, :map, allow_nil?: true, public?: true, writable?: true, default: %{}},
      {:analyzers, :map, allow_nil?: true, public?: true, writable?: true, default: %{}},
      {:pending_purge, :boolean,
       allow_nil?: false, public?: true, writable?: true, default: false},
      {:pending_analyzers, :boolean,
       allow_nil?: false, public?: true, writable?: true, default: false},
      {:pending_variants, :boolean,
       allow_nil?: false, public?: true, writable?: true, default: false},
      {:variant_of_blob_id, :uuid, allow_nil?: true, public?: true, writable?: true},
      {:variant_name, :string, allow_nil?: true, public?: true, writable?: true},
      {:variant_digest, :string, allow_nil?: true, public?: true, writable?: true}
    ]

    Enum.reduce(attrs, {:ok, dsl_state}, fn {name, type, opts}, {:ok, dsl_state} ->
      Ash.Resource.Builder.add_new_attribute(dsl_state, name, type, opts)
    end)
  end

  defp add_relationships({:ok, dsl_state}) do
    blob_resource = Spark.Dsl.Extension.get_persisted(dsl_state, :module)

    with {:ok, dsl_state} <-
           Ash.Resource.Builder.add_relationship(
             dsl_state,
             :belongs_to,
             :source_blob,
             blob_resource,
             source_attribute: :variant_of_blob_id,
             define_attribute?: false,
             read_action: :read_blobs,
             public?: true
           ) do
      Ash.Resource.Builder.add_relationship(
        dsl_state,
        :has_many,
        :variants,
        blob_resource,
        destination_attribute: :variant_of_blob_id,
        read_action: :read_blobs,
        public?: true
      )
    end
  end

  defp add_relationships({:error, error}), do: {:error, error}

  defp add_calculations({:ok, dsl_state}) do
    Ash.Resource.Builder.add_calculation(
      dsl_state,
      :parsed_service_opts,
      :term,
      AshStorage.BlobResource.Calculations.ParsedServiceOpts,
      public?: false,
      filterable?: false,
      sortable?: false
    )
  end

  defp add_calculations({:error, error}), do: {:error, error}

  defp add_actions({:ok, dsl_state}) do
    with {:ok, dsl_state} <-
           Ash.Resource.Builder.add_action(dsl_state, :create, :create_blob,
             accept: [
               :key,
               :filename,
               :content_type,
               :byte_size,
               :checksum,
               :service_name,
               :service_opts,
               :metadata,
               :analyzers
             ]
           ),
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
             accept: [:metadata, :analyzers, :pending_analyzers, :pending_variants],
             atomic_upgrade_with: :read_blobs
           ),
         {:ok, dsl_state} <-
           Ash.Resource.Builder.add_action(dsl_state, :update, :mark_for_purge,
             accept: [:pending_purge],
             atomic_upgrade_with: :read_blobs
           ),
         {:ok, dsl_state} <- add_complete_analysis_action(dsl_state),
         {:ok, dsl_state} <- add_run_pending_analyzers_action(dsl_state),
         {:ok, dsl_state} <- add_create_variant_action(dsl_state),
         {:ok, dsl_state} <- add_run_pending_variants_action(dsl_state) do
      {:ok, purge_change} =
        Ash.Resource.Builder.build_action_change(AshStorage.BlobResource.Changes.PurgeFile)

      Ash.Resource.Builder.add_action(dsl_state, :destroy, :purge_blob,
        changes: [purge_change],
        require_atomic?: false,
        atomic_upgrade_with: :read_blobs
      )
    end
  end

  defp add_actions({:error, error}), do: {:error, error}

  defp add_complete_analysis_action(dsl_state) do
    {:ok, analyzer_key_arg} =
      Ash.Resource.Builder.build_action_argument(:analyzer_key, :string, allow_nil?: false)

    {:ok, status_arg} =
      Ash.Resource.Builder.build_action_argument(:status, :string, allow_nil?: false)

    {:ok, metadata_to_merge_arg} =
      Ash.Resource.Builder.build_action_argument(:metadata_to_merge, :map, default: %{})

    {:ok, error_arg} =
      Ash.Resource.Builder.build_action_argument(:error, :string, allow_nil?: true)

    {:ok, write_error_arg} =
      Ash.Resource.Builder.build_action_argument(:write_error, :string, allow_nil?: true)

    {:ok, complete_change} =
      Ash.Resource.Builder.build_action_change(AshStorage.BlobResource.Changes.CompleteAnalysis)

    Ash.Resource.Builder.add_action(dsl_state, :update, :complete_analysis,
      accept: [],
      arguments: [analyzer_key_arg, status_arg, metadata_to_merge_arg, error_arg, write_error_arg],
      changes: [complete_change],
      atomic_upgrade_with: :read_blobs
    )
  end

  defp add_create_variant_action(dsl_state) do
    Ash.Resource.Builder.add_action(dsl_state, :create, :create_variant,
      accept: [
        :key,
        :filename,
        :content_type,
        :byte_size,
        :checksum,
        :service_name,
        :service_opts,
        :metadata,
        :variant_of_blob_id,
        :variant_name,
        :variant_digest
      ]
    )
  end

  defp add_run_pending_variants_action(dsl_state) do
    {:ok, change} =
      Ash.Resource.Builder.build_action_change(AshStorage.BlobResource.Changes.RunPendingVariants)

    Ash.Resource.Builder.add_action(dsl_state, :update, :run_pending_variants,
      accept: [],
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

    Ash.Resource.Builder.add_action(dsl_state, :update, :run_pending_analyzers,
      accept: [],
      require_atomic?: false,
      changes: [change],
      atomic_upgrade_with: :read_blobs
    )
  end
end
