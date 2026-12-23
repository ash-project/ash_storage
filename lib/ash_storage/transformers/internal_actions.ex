defmodule AshStorage.Transformers.InternalActions do
  @moduledoc false
  # What the blob and attachment resource transformers share about the actions
  # they generate: the generated action names, the fallback primary read, and
  # the read action of an AshOban trigger on one of the generated actions.
  #
  # The library calls only the actions it generates. The fallback `:read` is
  # there for Ash and for users: `Ash.read/2`, `Ash.get/3`, record loads,
  # aggregates and relationship-following policies need a primary read.

  alias Spark.Dsl.Transformer

  @doc """
  Refuses an action the resource declares under one of `names`, the actions
  AshStorage generates on it.
  """
  def check_names(dsl_state, names, kind) do
    module = Transformer.get_persisted(dsl_state, :module)

    dsl_state
    |> Transformer.get_entities([:actions])
    |> Enum.find(&(&1.name in names))
    |> case do
      nil ->
        :ok

      action ->
        error(module, [:actions, action.name], """
        #{inspect(module)} declares the action `#{inspect(action.name)}`. AshStorage generates \
        an action of that name on #{kind} resource. Rename yours; resource-level changes, \
        validations, preparations and policies apply to the generated action too.
        """)
    end
  end

  @doc """
  Adds the fallback primary `:read`, with the pagination of `defaults [:read]`,
  when the resource declares no primary read, as a read action entity or
  through `defaults`; whichever of this and Ash's `SetPrimaryActions` runs
  first, one of the two shows it.
  """
  def add_fallback_read(dsl_state, kind) do
    module = Transformer.get_persisted(dsl_state, :module)
    reads = user_reads(dsl_state)

    cond do
      reads.primary ->
        {:ok, dsl_state}

      :read in reads.names ->
        error(module, [:actions, :read], """
        #{inspect(module)} declares a read action named `:read` that is not primary, and no \
        primary read action. AshStorage adds a primary `:read` to #{kind} resource that \
        declares none. Mark the action `primary? true`, or give it another name.
        """)

      true ->
        # as Ash's `SetPrimaryActions` builds the read of `defaults [:read]`
        {:ok, pagination} =
          Ash.Resource.Builder.build_pagination(
            required?: false,
            offset?: true,
            keyset?: true,
            countable: Ash.DataLayer.data_layer_can?(dsl_state, {:query_aggregate, :count})
          )

        Ash.Resource.Builder.add_action(dsl_state, :read, :read,
          primary?: true,
          transaction?: false,
          pagination: pagination
        )
    end
  end

  @doc """
  Refuses an AshOban trigger on one of `actions` whose `read_action` names no
  read action of the resource, its own or one AshStorage generates. Without
  this, the compile fails inside AshOban with a `RuntimeError` that wraps a
  `KeyError` on `:pagination`.
  """
  def check_triggers(dsl_state, actions, generated_reads) do
    module = Transformer.get_persisted(dsl_state, :module)
    reads = user_reads(dsl_state)
    known = generated_reads ++ reads.names ++ if(reads.primary, do: [], else: [:read])

    dsl_state
    |> Transformer.get_entities([:oban, :triggers])
    |> Enum.filter(&(&1.action in actions))
    |> Enum.find_value(:ok, fn trigger ->
      if is_nil(trigger.read_action) or trigger.read_action in known do
        nil
      else
        error(module, [:oban, :triggers, trigger.name], """
        The AshOban trigger `#{inspect(trigger.name)}` on #{inspect(module)} runs \
        `#{inspect(trigger.action)}` and reads through `#{inspect(trigger.read_action)}`, which \
        is not a read action of the resource.
        """)
      end
    end)
  end

  @doc """
  Refuses an AshOban trigger named after one of `names` that runs another
  action: each must run the action of its name. AshStorage enqueues its jobs
  on the triggers of these names but `:sweep_blob`, which only its schedule
  runs. A trigger named after, or running, `:run_pending_variants`, which
  `:generate_variant` replaced, is refused with the trigger to write instead.
  """
  def check_trigger_names(dsl_state, names) do
    module = Transformer.get_persisted(dsl_state, :module)

    dsl_state
    |> Transformer.get_entities([:oban, :triggers])
    |> Enum.find_value(:ok, fn trigger ->
      cond do
        :run_pending_variants in [trigger.name, trigger.action] ->
          replaced_trigger(module, trigger)

        trigger.name in names and trigger.action != trigger.name ->
          wrong_action(module, trigger, names)

        true ->
          nil
      end
    end)
  end

  # The per-blob variant job is gone; its trigger would fail later on the
  # missing action with a message that does not say what replaced it
  defp replaced_trigger(module, trigger) do
    error(module, [:oban, :triggers, trigger.name], """
    The AshOban trigger `#{inspect(trigger.name)}` on #{inspect(module)} names \
    `:run_pending_variants`, which AshStorage no longer has. Variants are generated one job \
    per variant row, on a trigger named `:generate_variant`. Replace the trigger with:

        trigger :generate_variant do
          action :generate_variant
          read_action :read_blobs
          where expr(variant_due)
          max_attempts 3
        end
    """)
  end

  defp wrong_action(module, trigger, names) do
    error(module, [:oban, :triggers, trigger.name], """
    The AshOban trigger `#{inspect(trigger.name)}` on #{inspect(module)} runs \
    `#{inspect(trigger.action)}`. #{name_reason(trigger.name, names)} Set \
    `action #{inspect(trigger.name)}` on this trigger, or give the trigger another name.
    """)
  end

  defp name_reason(:sweep_blob, _names) do
    "This name is for the trigger that sweeps unattached blobs on its schedule, which must " <>
      "run the action of its name."
  end

  defp name_reason(_name, names) do
    listed = (names -- [:sweep_blob]) |> Enum.sort() |> Enum.map(&"`#{inspect(&1)}`")

    "AshStorage enqueues its jobs on the triggers named " <>
      "#{Enum.join(Enum.drop(listed, -1), ", ")} and #{List.last(listed)}, and each must run " <>
      "the action of its name."
  end

  @doc """
  Refuses an AshOban trigger named `:purge_blob`, `:sweep_blob` or
  `:generate_variant` without a `where`. The `:purge_blob` action purges any
  blob it is given that no attachment row references, so that trigger's
  `where` is all that keeps its scheduler from purging every unattached
  blob; without their `where`, the schedulers of the other two would
  enqueue a job for every blob.
  """
  def check_where(dsl_state) do
    module = Transformer.get_persisted(dsl_state, :module)

    dsl_state
    |> Transformer.get_entities([:oban, :triggers])
    |> Enum.find_value(:ok, fn trigger ->
      if trigger.name in [:purge_blob, :sweep_blob, :generate_variant] and is_nil(trigger.where) do
        error(module, [:oban, :triggers, trigger.name], where_message(trigger.name, module))
      end
    end)
  end

  defp where_message(:purge_blob, module) do
    """
    The AshOban trigger `:purge_blob` on #{inspect(module)} has no `where`. The \
    `:purge_blob` action purges any blob it is given that no attachment row references, \
    so without a `where` the trigger's scheduler would purge every unattached blob, not \
    only those awaiting a purge. Add this line to the trigger:

        where expr(state == :purging)
    """
  end

  defp where_message(:generate_variant, module) do
    """
    The AshOban trigger `:generate_variant` on #{inspect(module)} has no `where`. The \
    `:generate_variant` action leaves a blob alone that is no variant due, but without a \
    `where` the trigger's scheduler would enqueue a job for every blob, not only the variant \
    rows no call is generating. Add this line to the trigger:

        where expr(variant_due)
    """
  end

  defp where_message(:sweep_blob, module) do
    """
    The AshOban trigger `:sweep_blob` on #{inspect(module)} has no `where`. The \
    `:sweep_blob` action checks each blob it is given again, but without a `where` the \
    trigger's scheduler would enqueue a job for every blob, not only those the sweep \
    purges. Add this line to the trigger:

        where expr(sweepable)
    """
  end

  # The read actions the user declares, and which of them is primary
  defp user_reads(dsl_state) do
    reads =
      dsl_state
      |> Transformer.get_entities([:actions])
      |> Enum.filter(&(&1.type == :read))

    default_read? =
      dsl_state
      |> Transformer.get_option([:actions], :defaults)
      |> List.wrap()
      |> Enum.any?(&(&1 == :read or match?({:read, _}, &1)))

    names = Enum.map(reads, & &1.name) ++ if(default_read?, do: [:read], else: [])

    primary =
      case Enum.find(reads, & &1.primary?) do
        %{name: name} -> name
        nil -> if default_read?, do: :read
      end

    %{names: Enum.uniq(names), primary: primary}
  end

  @doc "The message of a blob resource's `:unique_key` identity."
  def key_message, do: "is already used by another file on this service"

  @doc """
  The options of an identity the library adds. On a data layer without unique
  constraints, which requires `pre_check_with` on every identity (ETS,
  Mnesia), the identity is checked before the insert, through the resource's
  primary read: a primary read that hides rows hides them from the check.
  """
  def identity_opts(dsl_state, opts) do
    # `pre_check_with` alone turns the check on. It is set here rather than
    # left to Ash's `SetPreCheckWith`, which may run before the transformer
    # that adds the identity, and which refuses `pre_check?` next to it.
    # Without a domain there is nothing to check with, and Ash says so.
    domain = Spark.Dsl.Transformer.get_persisted(dsl_state, :domain)

    if pre_check?(dsl_state) and domain,
      do: Keyword.put(opts, :pre_check_with, domain),
      else: opts
  end

  @doc """
  Whether the resource's data layer checks identities only before an action
  (ETS, Mnesia). That check is a `before_action` hook, so an update on such a
  data layer cannot be atomic.
  """
  def pre_check?(dsl_state) do
    data_layer = Ash.DataLayer.data_layer(dsl_state)

    Code.ensure_loaded?(data_layer) and function_exported?(data_layer, :verifiers, 0) and
      Ash.DataLayer.Verifiers.RequirePreCheckWith in data_layer.verifiers()
  end

  @doc """
  The primary key attribute of a blob resource, which every reference to a
  blob takes its name, type and constraints from: `{:ok, attribute}`, or an
  error when there is not exactly one. Takes the blob resource's DSL state,
  or a compiled blob resource.
  """
  def blob_key(dsl_state) when is_map(dsl_state) do
    module = Transformer.get_persisted(dsl_state, :module)

    dsl_state
    |> Transformer.get_entities([:attributes])
    |> Enum.filter(& &1.primary_key?)
    |> one_blob_key(module)
  end

  def blob_key(blob_resource) when is_atom(blob_resource) do
    Code.ensure_compiled!(blob_resource)

    blob_resource
    |> Ash.Resource.Info.primary_key()
    |> Enum.map(&Ash.Resource.Info.attribute(blob_resource, &1))
    |> one_blob_key(blob_resource)
  end

  defp one_blob_key([attribute], _module), do: {:ok, attribute}

  defp one_blob_key(attributes, module) do
    error(module, [:attributes], """
    #{inspect(module)} is a blob resource, and AshStorage refers to a blob by a single \
    primary key attribute, of any name and type. Its primary key is \
    #{describe_keys(Enum.map(attributes, & &1.name))}.
    """)
  end

  @doc "How a compile error describes a primary key that is not one attribute."
  def describe_keys([]), do: "empty"
  def describe_keys(keys), do: "made of " <> Enum.map_join(keys, ", ", &inspect/1)

  @doc """
  Refuses a foreign key on `relationship` that deletes or orphans the rows
  pointing at a blob when the blob goes: `on_delete: :delete` or `:nilify`
  in the resource's AshPostgres `references` block. The default rule refuses
  the blob's delete, which is what the library relies on; it removes the
  rows that point at a blob before the blob. A resource without that block,
  or without AshPostgres, has nothing to check.
  """
  def check_reference(dsl_state, relationship, what) do
    module = Transformer.get_persisted(dsl_state, :module)

    dsl_state
    |> Transformer.get_entities([:postgres, :references])
    |> Enum.find(&(Map.get(&1, :relationship) == relationship))
    |> case do
      %{on_delete: on_delete} when on_delete == :delete or on_delete == :nilify ->
        reference_error(module, relationship, on_delete, what)

      %{on_delete: {:nilify, _} = on_delete} ->
        reference_error(module, relationship, on_delete, what)

      _ ->
        :ok
    end
  end

  defp reference_error(module, relationship, on_delete, what) do
    error(module, [:postgres, :references, relationship], """
    #{inspect(module)} sets `on_delete: #{inspect(on_delete)}` on `reference \
    #{inspect(relationship)}`. The database would then #{deletes(on_delete)} the #{what} \
    that point at a blob when the blob is deleted, and leave their files in the service. \
    Leave `on_delete` unset: the default refuses to delete a blob that is still in use, \
    and AshStorage removes those rows itself before it deletes a blob. See the Database \
    guide.
    """)
  end

  defp deletes(:delete), do: "delete"
  defp deletes(_nilify), do: "clear the reference of"

  @doc "A compile error on `module` at `path`, as a transformer returns it."
  def error(module, path, message) do
    {:error, Spark.Error.DslError.exception(module: module, path: path, message: message)}
  end
end
