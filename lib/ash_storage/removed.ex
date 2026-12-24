defmodule AshStorage.Removed do
  @moduledoc false
  # The names that 1.0 removed, and what a resource that still writes one is
  # told when it compiles. Everything here is for an application that comes
  # from 0.x, and goes with 2.0. The code that finds a name stays where the
  # name is read. A removed module is compared by name only; it no longer
  # exists to load.

  @changes [AshStorage.Changes.HandleFileArgument, AshStorage.Changes.AttachFile]

  @doc "Whether `module` is one of the removed file-argument changes."
  defguard is_change(module) when module in @changes

  @doc """
  The message for the action `name` that uses the removed change `module` with
  `opts`.
  """
  @spec change(atom(), module(), keyword()) :: String.t()
  def change(name, module, opts \\ []) do
    "action #{inspect(name)} uses #{inspect(module)}, which was removed, so the " <>
      "action raises when it is called. Use #{attach_file(opts[:attachment], opts[:argument])} " <>
      "instead; see AshStorage.Changes.Builtins.attach_file/2"
  end

  defp attach_file(nil, _argument), do: "attach_file/2"

  defp attach_file(attachment, argument) when argument in [nil, attachment],
    do: "change attach_file(#{inspect(attachment)})"

  defp attach_file(attachment, argument),
    do: "change attach_file(#{inspect(attachment)}, argument: #{inspect(argument)})"

  @doc """
  Whether an AshOban trigger is named after, or runs, the per-blob variant
  job, which is gone. It would fail later on the missing action, with a
  message that does not say what replaced it.
  """
  @spec variants_trigger?(struct()) :: boolean()
  def variants_trigger?(trigger), do: :run_pending_variants in [trigger.name, trigger.action]

  @doc "The message for the trigger `name` of `resource` that `variants_trigger?/1` finds."
  @spec variants_trigger(module(), atom()) :: String.t()
  def variants_trigger(resource, name) do
    """
    The AshOban trigger `#{inspect(name)}` on #{inspect(resource)} names \
    `:run_pending_variants`, which AshStorage no longer has. Variants are generated one job \
    per variant row, on a trigger named `:generate_variant`. Replace the trigger with:

        trigger :generate_variant do
          action :generate_variant
          read_action :read_blobs
          where expr(variant_due)
          max_attempts 3
        end
    """
  end

  @doc "The message for a host that still sets `blob_resource` to the code `value`."
  @spec blob_resource(String.t()) :: String.t()
  def blob_resource(value) do
    """
    A host no longer names its blob resource: it uses the one its \
    `attachment_resource` names. Delete this line from the `storage` section:

        blob_resource #{value}
    """
  end

  @doc """
  What is wrong with a Disk service that is still defined with `:secret`,
  after the service's name.
  """
  @spec disk_secret() :: String.t()
  def disk_secret do
    "sets `:secret`, which AshStorage.Service.Disk no longer reads. Replace it with " <>
      "`:url_secret` to sign its URLs, where its AshStorage.Plug.DiskServe mount has a " <>
      "`:secret`, and with `:upload_secret` to take direct uploads, where it has an " <>
      "`:upload_url`; use the same value to keep URLs and upload targets that are out valid"
  end

  defmodule Storage do
    @moduledoc false
    # Imported inside a host's `storage` section only

    defmacro blob_resource(value) do
      raise Spark.Error.DslError,
        module: __CALLER__.module,
        path: [:storage, :blob_resource],
        location: :erl_anno.set_file(__CALLER__.file, :erl_anno.new(__CALLER__.line)),
        message: AshStorage.Removed.blob_resource(Macro.to_string(value))
    end
  end
end
