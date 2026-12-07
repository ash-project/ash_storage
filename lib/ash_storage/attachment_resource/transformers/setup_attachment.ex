defmodule AshStorage.AttachmentResource.Transformers.SetupAttachment do
  @moduledoc false
  use Spark.Dsl.Transformer

  @before_transformers [
    Ash.Resource.Transformers.DefaultAccept,
    Ash.Resource.Transformers.SetTypes
  ]

  def before?(transformer) when transformer in @before_transformers, do: true
  def before?(_), do: false

  alias AshStorage.AttachmentResource.Info
  alias AshStorage.Transformers.InternalActions

  import InternalActions, only: [error: 3]

  # The actions this transformer generates
  @generated_actions [:create_attachment, :read_attachments, :destroy_attachment]

  @doc false
  def generated_actions, do: @generated_actions

  def transform(dsl_state) do
    blob_resource =
      Spark.Dsl.Extension.get_opt(dsl_state, [:attachment], :blob_resource)

    belongs_to_resources = Info.parents(dsl_state)
    hosts = Info.hosts(dsl_state)

    # The blob resource is compiled first, and `blob_id` takes the name, type
    # and constraints of its primary key
    with :ok <- validate_hosts(dsl_state, hosts, belongs_to_resources),
         :ok <-
           InternalActions.check_names(dsl_state, @generated_actions, "an attachment"),
         :ok <- InternalActions.check_reference(dsl_state, :blob, "attachment rows"),
         {:ok, blob_key} <- InternalActions.blob_key(blob_resource) do
      dsl_state
      |> add_attributes(belongs_to_resources, blob_key)
      |> add_identities(belongs_to_resources)
      |> add_relationships(blob_resource, blob_key, belongs_to_resources)
      |> add_calculations(belongs_to_resources, hosts)
      |> add_actions()
      |> define_marker(blob_resource)
    end
  end

  # The module through which the blob resource finds this resource's rows
  # (`AshStorage.Registry`). It is defined in this resource's body, so it
  # belongs to the resource's source file: the application lists it, and it
  # goes when the resource does.
  defp define_marker({:ok, dsl_state}, blob_resource) do
    module = Spark.Dsl.Transformer.get_persisted(dsl_state, :module)

    {:ok,
     Spark.Dsl.Transformer.eval(
       dsl_state,
       [],
       AshStorage.Registry.define(module, blob_resource)
     )}
  end

  defp define_marker({:error, error}, _), do: {:error, error}

  # The hosts of a polymorphic attachment resource identify their rows by
  # record type, so the list has to map record types and resources one to
  # one. A resource with foreign keys identifies them by those instead.
  defp validate_hosts(dsl_state, hosts, belongs_to_resources) do
    module = Spark.Dsl.Transformer.get_persisted(dsl_state, :module)

    cond do
      hosts != [] and belongs_to_resources != [] ->
        error(
          module,
          [:attachment, :host],
          "#{inspect(module)} has both `host` and `belongs_to_resource` entries. " <>
            "An attachment resource identifies its owners either by record type " <>
            "(`host`) or by a foreign key (`belongs_to_resource`), not both."
        )

      host = Enum.find(hosts, &(&1.record_type == "")) ->
        error(
          module,
          [:attachment, :host],
          "#{inspect(module)} lists #{inspect(host.resource)} with an empty record type."
        )

      record_type = duplicate(hosts, & &1.record_type) ->
        error(
          module,
          [:attachment, :host],
          "#{inspect(module)} lists the record type #{inspect(record_type)} more than " <>
            "once. Each host needs a different record type: it is how a row names its owner."
        )

      resource = duplicate(hosts, & &1.resource) ->
        error(
          module,
          [:attachment, :host],
          "#{inspect(module)} lists #{inspect(resource)} more than once. " <>
            "A host has one record type."
        )

      true ->
        :ok
    end
  end

  defp duplicate(hosts, fun) do
    hosts
    |> Enum.map(fun)
    |> Enum.frequencies()
    |> Enum.find_value(fn {value, count} -> if count > 1, do: value end)
  end

  defp add_attributes(dsl_state, belongs_to_resources, blob_key) do
    base_attrs = [
      {:name, :string, allow_nil?: false, public?: true, writable?: false},
      {:blob_id, blob_key.type,
       allow_nil?: false, constraints: blob_key.constraints, public?: false, writable?: false},
      # `true` on the row of a `has_one_attached`, `nil` on the rows of a
      # `has_many_attached`; `nil`s are distinct, so the identity below allows
      # one row per owner and name for the first and any number for the second
      {:single, :boolean, allow_nil?: true, public?: false, writable?: false}
    ]

    polymorphic_attrs =
      if belongs_to_resources == [] do
        [
          {:record_type, :string, allow_nil?: false, public?: false, writable?: false},
          {:record_id, :string, allow_nil?: false, public?: false, writable?: false}
        ]
      else
        []
      end

    with {:ok, dsl_state} <-
           Enum.reduce(base_attrs ++ polymorphic_attrs, {:ok, dsl_state}, fn {name, type, opts},
                                                                             {:ok, dsl_state} ->
             Ash.Resource.Builder.add_new_attribute(dsl_state, name, type, opts)
           end) do
      Ash.Resource.Builder.add_new_create_timestamp(dsl_state, :inserted_at,
        public?: false,
        writable?: false
      )
    end
  end

  @single_message "already has a file attached under this name"

  # One identity per owner: per `belongs_to_resource` on its foreign key, or
  # on the record type and id of a polymorphic resource
  # sobelow_skip ["DOS.BinToAtom"]
  defp add_identities({:ok, dsl_state}, belongs_to_resources) do
    opts = InternalActions.identity_opts(dsl_state, message: @single_message)

    identities =
      case belongs_to_resources do
        [] ->
          [{:unique_single_record, [:record_type, :record_id, :name, :single]}]

        parents ->
          Enum.map(parents, &{:"unique_single_#{&1.name}", [:"#{&1.name}_id", :name, :single]})
      end

    Enum.reduce(identities, {:ok, dsl_state}, fn {name, keys}, {:ok, dsl_state} ->
      Ash.Resource.Builder.add_new_identity(dsl_state, name, keys, opts)
    end)
  end

  defp add_identities({:error, error}, _), do: {:error, error}

  defp add_relationships({:ok, dsl_state}, blob_resource, blob_key, belongs_to_resources) do
    with {:ok, dsl_state} <-
           Ash.Resource.Builder.add_relationship(
             dsl_state,
             :belongs_to,
             :blob,
             blob_resource,
             define_attribute?: false,
             allow_nil?: false,
             source_attribute: :blob_id,
             destination_attribute: blob_key.name,
             public?: true,
             read_action: :read_blobs
           ) do
      Enum.reduce(belongs_to_resources, {:ok, dsl_state}, fn %{
                                                               name: name,
                                                               resource: resource,
                                                               attribute_type: attribute_type
                                                             },
                                                             {:ok, dsl_state} ->
        opts =
          if attribute_type do
            [
              allow_nil?: true,
              public?: true,
              attribute_public?: false,
              attribute_writable?: false,
              attribute_type: attribute_type
            ]
          else
            [
              allow_nil?: true,
              public?: true,
              attribute_public?: false,
              attribute_writable?: false
            ]
          end

        Ash.Resource.Builder.add_relationship(dsl_state, :belongs_to, name, resource, opts)
      end)
    end
  end

  defp add_relationships({:error, error}, _, _, _), do: {:error, error}

  defp add_calculations({:ok, dsl_state}, belongs_to_resources, hosts) do
    parent_resources =
      Enum.map(belongs_to_resources, fn %{name: name, resource: resource} ->
        {name, resource}
      end)

    # The reverse lookup from a stored record type to its host
    hosts = Map.new(hosts, &{&1.record_type, &1.resource})

    Ash.Resource.Builder.add_calculation(
      dsl_state,
      :url,
      :string,
      {AshStorage.Calculations.Url, parent_resources: parent_resources, hosts: hosts},
      public?: true,
      authorize?: true,
      filterable?: false,
      sortable?: false
    )
  end

  defp add_calculations({:error, error}, _, _), do: {:error, error}

  # The create accepts nothing: `AshStorage.Pipeline.Rows` sets the row's
  # attributes, none of which is writable
  defp add_actions({:ok, dsl_state}) do
    with {:ok, dsl_state} <-
           Ash.Resource.Builder.add_action(dsl_state, :create, :create_attachment, accept: []),
         {:ok, dsl_state} <-
           Ash.Resource.Builder.add_action(dsl_state, :read, :read_attachments),
         {:ok, dsl_state} <-
           Ash.Resource.Builder.add_action(dsl_state, :destroy, :destroy_attachment,
             atomic_upgrade_with: :read_attachments
           ) do
      InternalActions.add_fallback_read(dsl_state, "an attachment")
    end
  end

  defp add_actions({:error, error}), do: {:error, error}
end
