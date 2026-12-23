defmodule AshStorage.Transformers.SetupStorage do
  @moduledoc false
  use Spark.Dsl.Transformer

  # ash_oban is optional: a trigger exists only where it is present
  @compile {:no_warn_undefined, {AshOban.Info, :oban_triggers, 1}}

  require Ash.Expr

  alias AshStorage.AttachmentResource.Info, as: AttachmentInfo
  alias AshStorage.Transformers.InternalActions

  @before_transformers [
    Ash.Resource.Transformers.DefaultAccept,
    Ash.Resource.Transformers.SetTypes
  ]

  def before?(transformer) when transformer in @before_transformers, do: true
  def before?(_), do: false

  def transform(dsl_state) do
    all_entities = Spark.Dsl.Extension.get_entities(dsl_state, [:storage])

    attachments =
      Enum.filter(all_entities, &match?(%AshStorage.AttachmentDefinition{}, &1))

    attachment_resource = Spark.Dsl.Extension.get_opt(dsl_state, [:storage], :attachment_resource)

    with :ok <- check_oban_triggers(dsl_state, attachments),
         :ok <- check_reserved_names(dsl_state, attachments),
         :ok <- check_analyzer_names(dsl_state, attachments),
         :ok <- check_variant_data(dsl_state, attachments),
         :ok <- check_on_demand(dsl_state, attachments),
         {:ok, key} <- record_key(dsl_state, attachments),
         {:ok, owner} <- owner(dsl_state, attachments, attachment_resource),
         :ok <- check_blob_resource(dsl_state, attachments, attachment_resource),
         :ok <- check_key_type(dsl_state, key, owner, attachment_resource),
         {:ok, blob_key} <- blob_key(dsl_state, attachments) do
      dsl_state
      |> maybe_add_dependent_change(attachments)
      |> add_relationships(attachments, attachment_resource, key, owner)
      |> add_url_calculations(attachments)
      |> add_attachment_actions(attachments, blob_key)
    end
  end

  # An `analyze: :oban` analyzer or a `generate: :oban` variant asks for a job,
  # which AshStorage enqueues on the blob resource's trigger named after the
  # action (`AshStorage.Pipeline.Triggers`). This reads the blob
  # resource's `oban` section when the host compiles; it raises here, where an
  # error stops the compile, rather than in a verifier, whose errors are
  # printed as warnings.
  @jobs [
    analyzers: {:run_pending_analyzers, "pending_analyzers == true", "RunPendingAnalyzers"},
    variants: {:generate_variant, "variant_due", "GenerateVariant"}
  ]

  defp check_oban_triggers(dsl_state, attachments) do
    asks =
      for attachment_def <- attachments,
          {kind, items} <- [
            analyzers: Enum.filter(attachment_def.analyzers || [], &(&1.analyze == :oban)),
            variants: Enum.filter(attachment_def.variants || [], &(&1.generate == :oban))
          ],
          item <- items,
          do: {attachment_def, kind, item}

    case asks do
      [] ->
        :ok

      asks ->
        blob_resource = Spark.Dsl.Extension.get_opt(dsl_state, [:storage], :blob_resource)
        Code.ensure_compiled!(blob_resource)

        Enum.find_value(asks, :ok, fn {attachment_def, kind, item} ->
          {action, _, _} = Keyword.fetch!(@jobs, kind)

          if AshStorage.Pipeline.Triggers.declared?(blob_resource, action) do
            nil
          else
            missing_trigger(dsl_state, blob_resource, attachment_def, kind, item)
          end
        end)
    end
  end

  defp missing_trigger(dsl_state, blob_resource, attachment_def, kind, item) do
    module = Spark.Dsl.Extension.get_persisted(dsl_state, :module)
    {action, where, camelized} = Keyword.fetch!(@jobs, kind)

    asked =
      case kind do
        :analyzers -> "the analyzer #{inspect(item.module)} with `analyze: :oban`"
        :variants -> "the variant #{inspect(item.name)} with `generate: :oban`"
      end

    oban? = AshOban in List.wrap(Spark.Dsl.Extension.get_persisted(blob_resource, :extensions))

    add =
      case oban? && Enum.find(AshOban.Info.oban_triggers(blob_resource), &(&1.action == action)) do
        %{name: other} ->
          "Its trigger `#{inspect(other)}` runs that action, but AshStorage enqueues the job " <>
            "on the trigger named `#{inspect(action)}`. Rename it:"

        _ when oban? ->
          "Add one to #{inspect(blob_resource)}:"

        _ ->
          "Add `AshOban` to the extensions of #{inspect(blob_resource)}, and a trigger:"
      end

    {:error,
     Spark.Error.DslError.exception(
       module: module,
       path: [:storage, entity(attachment_def), attachment_def.name],
       message: """
       #{inspect(module)}'s attachment #{inspect(attachment_def.name)} runs #{asked}, \
       which needs a background job, but its blob resource #{inspect(blob_resource)} has \
       no AshOban trigger named `#{inspect(action)}`. #{add}

           oban do
             triggers do
               trigger #{inspect(action)} do
                 action #{inspect(action)}
                 read_action :read_blobs
                 where expr(#{where})
                 scheduler_module_name #{inspect(blob_resource)}.#{camelized}Scheduler
                 worker_module_name #{inspect(blob_resource)}.#{camelized}Worker
               end
             end
           end
       """
     )}
  end

  # Two analyzers of one attachment with the same name would share one
  # entry and one result. Raised here, where an error stops the compile, as a
  # verifier's errors are printed as warnings.
  defp check_analyzer_names(dsl_state, attachments) do
    Enum.find_value(attachments, :ok, fn attachment_def ->
      attachment_def.analyzers
      |> List.wrap()
      |> Enum.group_by(& &1.name)
      |> Enum.find(fn {_name, analyzers} -> length(analyzers) > 1 end)
      |> case do
        nil -> nil
        {name, analyzers} -> duplicate_analyzer(dsl_state, attachment_def, name, analyzers)
      end
    end)
  end

  defp duplicate_analyzer(dsl_state, attachment_def, name, analyzers) do
    module = Spark.Dsl.Extension.get_persisted(dsl_state, :module)

    declared =
      Enum.map_join(analyzers, "\n", &"    analyzer #{inspect(&1.name)}, #{inspect(&1.module)}")

    {:error,
     Spark.Error.DslError.exception(
       module: module,
       path: [:storage, entity(attachment_def), attachment_def.name, :analyzer, name],
       message: """
       #{inspect(module)}'s attachment #{inspect(attachment_def.name)} declares more than \
       one analyzer named #{inspect(name)}:

       #{declared}

       An analyzer's name is unique within its attachment. An analyzer without a name is \
       named after its module's last segment; name the others differently, as in \
       `analyzer :other_name, Module`.
       """
     )}
  end

  # A variant's options and `version` are part of its digest, which encodes
  # data only, the same on every OTP release
  defp check_variant_data(dsl_state, attachments) do
    Enum.find_value(attachments, :ok, fn attachment_def ->
      Enum.find_value(attachment_def.variants || [], fn variant ->
        case AshStorage.VariantDefinition.check_data(variant) do
          :ok -> nil
          {:error, value} -> variant_data_error(dsl_state, attachment_def, variant, value)
        end
      end)
    end)
  end

  defp variant_data_error(dsl_state, attachment_def, variant, value) do
    module = Spark.Dsl.Extension.get_persisted(dsl_state, :module)

    {:error,
     Spark.Error.DslError.exception(
       module: module,
       path: [:storage, entity(attachment_def), attachment_def.name, :variant, variant.name],
       message: """
       The variant #{inspect(variant.name)} of #{inspect(module)}'s attachment \
       #{inspect(attachment_def.name)} has #{inspect(value)} in its options or `version`. A \
       variant's options and `version` make its digest, and may hold only atoms, strings, \
       numbers, and tuples, lists and maps of them: no functions, pids, references, ports or \
       structs.
       """
     )}
  end

  # A variant generated on demand is generated on the first request to its
  # URL, which only `AshStorage.Plug.Blobs` answers: the attachment has to
  # declare `serve_through :app`, itself or through the `storage` section.
  # Only what is declared counts. A service without `:url` is served through
  # the application when the blob resource has a `base_url`, but both are
  # known at run time only, from the configuration.
  defp check_on_demand(dsl_state, attachments) do
    section = Spark.Dsl.Extension.get_opt(dsl_state, [:storage], :serve_through, :service)

    attachments
    |> Enum.reject(&((&1.serve_through || section) == :app))
    |> Enum.find_value(:ok, fn attachment_def ->
      case Enum.find(attachment_def.variants || [], &(&1.generate == :on_demand)) do
        nil -> nil
        variant -> on_demand_error(dsl_state, attachment_def, variant)
      end
    end)
  end

  defp on_demand_error(dsl_state, attachment_def, variant) do
    {:error,
     Spark.Error.DslError.exception(
       module: Spark.Dsl.Extension.get_persisted(dsl_state, :module),
       path: [:storage, entity(attachment_def), attachment_def.name, :variant, variant.name],
       message:
         "variant #{inspect(variant.name)} of #{inspect(attachment_def.name)} is generated " <>
           "on demand, which needs the attachment's URLs to go through the application. " <>
           "Either declare `serve_through :app` (on the attachment or in the `storage` " <>
           "section) and mount `AshStorage.Plug.Blobs`, or generate the variant when the " <>
           "file is attached, with `generate: :eager` or `generate: :oban`."
     )}
  end

  defp entity(%{type: :one}), do: :has_one_attached
  defp entity(%{type: :many}), do: :has_many_attached

  # The names this transformer adds to a host, per attachment. A name the
  # resource already uses would otherwise fail with Ash's error about duplicate
  # names, which does not say where the second one comes from.
  # sobelow_skip ["DOS.BinToAtom"]
  defp reserved_names(attachment_def) do
    name = attachment_def.name
    url = if attachment_def.type == :many, do: "urls", else: "url"

    fields =
      [name, :"#{name}_#{url}"] ++
        Enum.map(attachment_def.variants || [], &:"#{name}_#{&1.name}_#{url}")

    actions = [:"attach_#{name}", :"detach_#{name}", :"purge_#{name}"]

    Enum.map(fields, &{:field, &1, name}) ++ Enum.map(actions, &{:action, &1, name})
  end

  defp check_reserved_names(dsl_state, attachments) do
    module = Spark.Dsl.Extension.get_persisted(dsl_state, :module)

    actions =
      dsl_state
      |> Spark.Dsl.Transformer.get_entities([:actions])
      |> Map.new(&{&1.name, {"action", :actions}})

    fields =
      [
        {[:attributes], "attribute"},
        {[:relationships], "relationship"},
        {[:calculations], "calculation"},
        {[:aggregates], "aggregate"}
      ]
      |> Enum.flat_map(fn {path, kind} ->
        dsl_state
        |> Spark.Dsl.Transformer.get_entities(path)
        |> Enum.map(&{&1.name, {kind, hd(path)}})
      end)
      |> Map.new()

    attachments
    |> Enum.flat_map(&reserved_names/1)
    |> Enum.find_value(:ok, fn {type, name, attachment} ->
      declared = if type == :action, do: actions, else: fields

      case Map.fetch(declared, name) do
        {:ok, {kind, section}} -> clash(module, section, kind, name, attachment)
        :error -> nil
      end
    end)
  end

  defp clash(module, section, kind, name, attachment) do
    {:error,
     Spark.Error.DslError.exception(
       module: module,
       path: [section, name],
       message: """
       #{inspect(module)} declares the #{kind} `#{inspect(name)}`, which AshStorage generates \
       for the attachment `#{inspect(attachment)}`. Rename the #{kind} or the attachment.
       """
     )}
  end

  # Attachment rows hold one value that identifies their host record, so a host
  # needs exactly one primary key attribute
  defp record_key(_dsl_state, []), do: {:ok, nil}

  defp record_key(dsl_state, _attachments) do
    case dsl_state
         |> Spark.Dsl.Extension.get_entities([:attributes])
         |> Enum.filter(& &1.primary_key?)
         |> Enum.map(& &1.name) do
      [key] ->
        {:ok, key}

      keys ->
        resource = Spark.Dsl.Extension.get_persisted(dsl_state, :module)

        {:error,
         Spark.Error.DslError.exception(
           module: resource,
           path: [:storage],
           message: """
           #{inspect(resource)} declares attachments, and AshStorage identifies the \
           record an attachment belongs to by a single primary key attribute. \
           The resource's primary key is #{InternalActions.describe_keys(keys)}.
           """
         )}
    end
  end

  # How the attachment resource's rows name a record of this host: a
  # `belongs_to_resource` entry for it, or the record type of its `host` entry.
  # A host that is in neither does not compile.
  defp owner(_dsl_state, [], _attachment_resource), do: {:ok, nil}

  defp owner(dsl_state, _attachments, attachment_resource) do
    resource = Spark.Dsl.Extension.get_persisted(dsl_state, :module)

    cond do
      parent = AttachmentInfo.parent(attachment_resource, resource) ->
        {:ok, {:parent, parent}}

      host = AttachmentInfo.host(attachment_resource, resource) ->
        {:ok, {:record_type, host.record_type}}

      AttachmentInfo.parents(attachment_resource) != [] ->
        not_listed(resource, """
        #{inspect(resource)} attaches files through #{inspect(attachment_resource)}, which has
        `belongs_to_resource` for other resources only. Add
        `belongs_to_resource :#{short_name(resource)}, #{inspect(resource)}` to it, or use another attachment
        resource.
        """)

      true ->
        not_listed(resource, """
        #{inspect(resource)} attaches files through #{inspect(attachment_resource)}, which stores
        the owner of each row as a record type and does not list #{inspect(resource)}.
        Add it to that resource's `attachment` section:

            host "#{short_name(resource)}", #{inspect(resource)}

        The first argument is stored in each attachment row's `record_type`.
        To keep rows written before this was required, use the value they have:

            host "#{resource}", #{inspect(resource)}
        """)
    end
  end

  # A blob resource finds the rows that reference its blobs through the
  # attachment resources that name it. A row written through an attachment
  # resource of another blob resource would not keep its blob. `owner/3` has
  # read the attachment resource already.
  defp check_blob_resource(_dsl_state, [], _attachment_resource), do: :ok

  defp check_blob_resource(dsl_state, _attachments, attachment_resource) do
    resource = Spark.Dsl.Extension.get_persisted(dsl_state, :module)
    blob_resource = Spark.Dsl.Extension.get_opt(dsl_state, [:storage], :blob_resource)
    named = Spark.Dsl.Extension.get_opt(attachment_resource, [:attachment], :blob_resource)

    if named == blob_resource do
      :ok
    else
      not_listed(resource, """
      #{inspect(resource)} uses the blob resource #{inspect(blob_resource)} with the \
      attachment resource #{inspect(attachment_resource)}, which is an attachment resource \
      of #{inspect(named)}. A host's `blob_resource` has to be the one its \
      `attachment_resource` names: set `blob_resource #{inspect(named)}`, or use an \
      attachment resource of #{inspect(blob_resource)}.
      """)
    end
  end

  # The blob resource's primary key, which the `blob_id` argument of
  # `detach_<name>` and `purge_<name>` takes its type from
  defp blob_key(_dsl_state, []), do: {:ok, nil}

  defp blob_key(dsl_state, _attachments) do
    dsl_state
    |> Spark.Dsl.Extension.get_opt([:storage], :blob_resource)
    |> InternalActions.blob_key()
  end

  # A polymorphic attachment resource stores the host's key as text in
  # `record_id`, and the relationship casts the key to text to match it; that
  # cast agrees with how the key is written only for these storage types
  @record_id_types [:uuid, :integer, :string, :text]

  defp check_key_type(_dsl_state, nil, _owner, _attachment_resource), do: :ok

  defp check_key_type(dsl_state, key, owner, attachment_resource) do
    resource = Spark.Dsl.Extension.get_persisted(dsl_state, :module)

    attribute =
      dsl_state
      |> Spark.Dsl.Extension.get_entities([:attributes])
      |> Enum.find(&(&1.name == key))

    storage_type = storage_type(attribute.type, attribute.constraints)

    case owner do
      {:record_type, _} when storage_type in @record_id_types ->
        :ok

      {:record_type, _} ->
        not_listed(resource, """
        #{inspect(resource)}'s primary key #{inspect(key)} is of type \
        #{describe_type(attribute.type)}, and #{inspect(attachment_resource)} stores the owner of \
        each row as a record type and an id in text, which works for a UUID, an integer \
        or a string key only. Use an attachment resource with \
        `belongs_to_resource :#{short_name(resource)}, #{inspect(resource)}, attribute_type: \
        #{describe_type(attribute.type)}` for this host.
        """)

      {:parent, parent} ->
        check_foreign_key(resource, key, attribute, storage_type, parent, attachment_resource)
    end
  end

  # A `belongs_to_resource` refers to the host's `:id`, through a foreign key
  # of its `attribute_type` (UUID by default). The attachment resource cannot
  # read the host when it compiles, since the host reads the attachment
  # resource, so the host checks the pair here.
  # sobelow_skip ["DOS.BinToAtom"]
  defp check_foreign_key(resource, key, attribute, storage_type, parent, attachment_resource) do
    foreign_type = parent.attribute_type || :uuid
    foreign_key = :"#{parent.name}_id"

    cond do
      key != :id ->
        not_listed(resource, """
        #{inspect(attachment_resource)} refers to #{inspect(resource)} through \
        `belongs_to_resource #{inspect(parent.name)}`, which points at an attribute \
        named :id, but #{inspect(resource)}'s primary key is #{inspect(key)}. Use a \
        polymorphic attachment resource for this host, with \
        `host "#{parent.name}", #{inspect(resource)}`.
        """)

      storage_type(foreign_type, []) != storage_type ->
        not_listed(resource, """
        #{inspect(attachment_resource)} refers to #{inspect(resource)} through \
        `belongs_to_resource #{inspect(parent.name)}`, whose foreign key \
        #{inspect(foreign_key)} is of type #{describe_type(foreign_type)}, but \
        #{inspect(resource)}'s primary key #{inspect(key)} is of type \
        #{describe_type(attribute.type)}. Set `attribute_type: #{describe_type(attribute.type)}` on that \
        `belongs_to_resource`.
        """)

      true ->
        :ok
    end
  end

  # A type as a user writes it: its short name, such as `:integer`
  defp describe_type(type) do
    module = Ash.Type.get_type(type)

    case Enum.find(Ash.Type.short_names(), fn {_short, mod} -> mod == module end) do
      {short, _} -> inspect(short)
      nil -> inspect(type)
    end
  end

  defp storage_type(type, constraints) do
    type |> Ash.Type.get_type() |> Ash.Type.storage_type(constraints || [])
  end

  defp not_listed(resource, message) do
    {:error,
     Spark.Error.DslError.exception(
       module: resource,
       path: [:storage, :attachment_resource],
       message: message
     )}
  end

  # The last part of a module's name, underscored: `MyApp.BlogPost` is `blog_post`
  defp short_name(resource), do: resource |> Module.split() |> List.last() |> Macro.underscore()

  defp maybe_add_dependent_change(dsl_state, attachments) do
    has_dependent? =
      Enum.any?(attachments, fn att ->
        att.dependent in [:purge, :detach]
      end)

    if has_dependent? do
      Ash.Resource.Builder.add_change(
        dsl_state,
        AshStorage.Changes.HandleDependentAttachments,
        on: :destroy
      )
    else
      {:ok, dsl_state}
    end
  end

  # sobelow_skip ["DOS.BinToAtom"]
  defp add_relationships({:ok, dsl_state}, attachments, attachment_resource, key, owner) do
    Enum.reduce(attachments, {:ok, dsl_state}, fn attachment_def, {:ok, dsl_state} ->
      rel_type =
        case attachment_def.type do
          :one -> :has_one
          :many -> :has_many
        end

      opts =
        [
          source_attribute: key,
          filters: relationship_filters(attachment_def, owner, key),
          read_action: :read_attachments,
          public?: true
        ] ++ join_opts(owner)

      opts =
        if attachment_def.sort do
          Keyword.put(opts, :sort, attachment_def.sort)
        else
          opts
        end

      Ash.Resource.Builder.add_relationship(
        dsl_state,
        rel_type,
        attachment_def.name,
        attachment_resource,
        opts
      )
    end)
  end

  defp add_relationships({:error, error}, _, _, _, _), do: {:error, error}

  # A polymorphic attachment resource is shared by every host resource that
  # names it, so its relationship has to match the host's record type as well
  # as the attachment name. With `belongs_to_resource` the foreign key joins
  # the rows. A polymorphic row holds the host's key as text in `record_id`,
  # which a join on the key would compare with a key of another type
  # (`uuid = text` on Postgres, an integer that never equals a string on ETS),
  # so the relationship joins on nothing and its filters cast the key instead.
  # `source_attribute` stays set: loading the relationship for a calculation
  # selects it.
  # sobelow_skip ["DOS.BinToAtom"]
  defp join_opts({:parent, parent}), do: [destination_attribute: :"#{parent.name}_id"]
  defp join_opts({:record_type, _}), do: [no_attributes?: true]

  defp relationship_filters(attachment_def, owner, key) do
    name_filter = %Ash.Resource.Dsl.Filter{
      filter: Ash.Expr.expr(name == ^to_string(attachment_def.name))
    }

    case owner do
      {:record_type, record_type} ->
        [
          name_filter,
          %Ash.Resource.Dsl.Filter{filter: Ash.Expr.expr(record_type == ^record_type)},
          %Ash.Resource.Dsl.Filter{
            filter: Ash.Expr.expr(record_id == type(parent(^Ash.Expr.ref(key)), :string))
          }
        ]

      {:parent, _parent} ->
        [name_filter]
    end
  end

  # The URL calculations load the attachment rows and their blobs with the
  # reader's authorization (`authorize?: true`), so a reader the attachment or
  # blob resource's read policies refuse gets no URL for that file
  # sobelow_skip ["DOS.BinToAtom"]
  defp add_url_calculations({:ok, dsl_state}, attachments) do
    resource = Spark.Dsl.Extension.get_persisted(dsl_state, :module)

    Enum.reduce(attachments, {:ok, dsl_state}, fn attachment_def, {:ok, dsl_state} ->
      with {:ok, dsl_state} <- add_base_url_calculation(dsl_state, attachment_def, resource) do
        add_variant_url_calculations(dsl_state, attachment_def, resource)
      end
    end)
  end

  defp add_url_calculations({:error, error}, _), do: {:error, error}

  # sobelow_skip ["DOS.BinToAtom"]
  defp add_base_url_calculation(dsl_state, attachment_def, resource) do
    case attachment_def.type do
      :one ->
        Ash.Resource.Builder.add_calculation(
          dsl_state,
          :"#{attachment_def.name}_url",
          :string,
          {AshStorage.Calculations.AttachmentUrl,
           attachment_name: attachment_def.name, resource: resource},
          public?: true,
          authorize?: true,
          filterable?: false,
          sortable?: false
        )

      :many ->
        Ash.Resource.Builder.add_calculation(
          dsl_state,
          :"#{attachment_def.name}_urls",
          {:array, :string},
          {AshStorage.Calculations.AttachmentUrls,
           attachment_name: attachment_def.name, resource: resource},
          public?: true,
          authorize?: true,
          filterable?: false,
          sortable?: false
        )
    end
  end

  # sobelow_skip ["DOS.BinToAtom"]
  defp add_variant_url_calculations(dsl_state, attachment_def, resource) do
    variants = attachment_def.variants || []

    Enum.reduce(variants, {:ok, dsl_state}, fn variant_def, {:ok, dsl_state} ->
      case attachment_def.type do
        :one ->
          Ash.Resource.Builder.add_calculation(
            dsl_state,
            :"#{attachment_def.name}_#{variant_def.name}_url",
            :string,
            {AshStorage.Calculations.VariantUrl,
             attachment_name: attachment_def.name,
             variant_name: variant_def.name,
             resource: resource},
            public?: true,
            authorize?: true,
            filterable?: false,
            sortable?: false
          )

        :many ->
          Ash.Resource.Builder.add_calculation(
            dsl_state,
            :"#{attachment_def.name}_#{variant_def.name}_urls",
            {:array, :string},
            {AshStorage.Calculations.VariantUrls,
             attachment_name: attachment_def.name,
             variant_name: variant_def.name,
             resource: resource},
            public?: true,
            authorize?: true,
            filterable?: false,
            sortable?: false
          )
      end
    end)
  end

  # sobelow_skip ["DOS.BinToAtom"]
  defp add_attachment_actions({:ok, dsl_state}, attachments, blob_key) do
    Enum.reduce(attachments, {:ok, dsl_state}, fn attachment_def, {:ok, dsl_state} ->
      name = attachment_def.name

      with {:ok, dsl_state} <- add_attach_action(dsl_state, name),
           {:ok, dsl_state} <- add_detach_action(dsl_state, name, blob_key) do
        add_purge_action(dsl_state, name, blob_key)
      end
    end)
  end

  defp add_attachment_actions({:error, error}, _, _), do: {:error, error}

  # sobelow_skip ["DOS.BinToAtom"]
  defp add_attach_action(dsl_state, name) do
    {:ok, io_arg} =
      Ash.Resource.Builder.build_action_argument(:io, :term, allow_nil?: false)

    {:ok, filename_arg} =
      Ash.Resource.Builder.build_action_argument(:filename, :string, allow_nil?: false)

    {:ok, content_type_arg} =
      Ash.Resource.Builder.build_action_argument(:content_type, :string,
        default: "application/octet-stream"
      )

    {:ok, metadata_arg} =
      Ash.Resource.Builder.build_action_argument(:metadata, :map, default: %{})

    {:ok, change} =
      Ash.Resource.Builder.build_action_change({AshStorage.Changes.Attach, attachment_name: name})

    Ash.Resource.Builder.add_action(dsl_state, :update, :"attach_#{name}",
      accept: [],
      require_atomic?: false,
      arguments: [io_arg, filename_arg, content_type_arg, metadata_arg],
      changes: [change]
    )
  end

  # sobelow_skip ["DOS.BinToAtom"]
  defp add_detach_action(dsl_state, name, blob_key) do
    {:ok, blob_id_arg} = blob_id_argument(blob_key)

    {:ok, all_arg} =
      Ash.Resource.Builder.build_action_argument(:all, :boolean, default: false)

    {:ok, change} =
      Ash.Resource.Builder.build_action_change({AshStorage.Changes.Detach, attachment_name: name})

    Ash.Resource.Builder.add_action(dsl_state, :update, :"detach_#{name}",
      accept: [],
      require_atomic?: false,
      arguments: [blob_id_arg, all_arg],
      changes: [change]
    )
  end

  # sobelow_skip ["DOS.BinToAtom"]
  defp add_purge_action(dsl_state, name, blob_key) do
    {:ok, blob_id_arg} = blob_id_argument(blob_key)

    {:ok, all_arg} =
      Ash.Resource.Builder.build_action_argument(:all, :boolean, default: false)

    {:ok, change} =
      Ash.Resource.Builder.build_action_change({AshStorage.Changes.Purge, attachment_name: name})

    Ash.Resource.Builder.add_action(dsl_state, :update, :"purge_#{name}",
      accept: [],
      require_atomic?: false,
      arguments: [blob_id_arg, all_arg],
      changes: [change]
    )
  end

  # The id of a blob, of the type and constraints of the blob resource's key
  defp blob_id_argument(blob_key) do
    Ash.Resource.Builder.build_action_argument(:blob_id, blob_key.type,
      constraints: blob_key.constraints
    )
  end
end
