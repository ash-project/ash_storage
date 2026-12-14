defmodule AshStorage.AttachmentDefinition do
  @moduledoc "Represents a configured attachment on a resource"
  defstruct [
    :name,
    :type,
    :service,
    :dependent,
    :path,
    :sort,
    :max_size,
    :__spark_metadata__,
    analyzers: [],
    variants: []
  ]

  @type t :: %__MODULE__{}

  @shared_schema [
    name: [
      type: :atom,
      doc: "The name of the attachment (e.g. `:avatar`, `:documents`).",
      required: true
    ],
    service: [
      type: :atom,
      doc:
        "The name of the storage service for this attachment, one the blob resource declares in its `services` section. Overrides the resource's `service`.",
      required: false
    ],
    dependent: [
      type: {:one_of, [:purge, :detach, false]},
      doc:
        "What to do with the attachment when the parent record is destroyed. `:purge` deletes the blob and file, `:detach` removes the association, `false` does nothing.",
      default: :purge
    ],
    path: [
      type: {:fun, 2},
      doc:
        "Specify a path for the key. Accepts a 2-arity function `fn ctx, changeset -> ...`. The changeset is `nil` for direct uploads, which have no parent action, so use `ctx.actor` and `ctx.tenant` for a path that works in both. When path is not specified, falls back to the tenant if available. The result must be a valid storage key, see `AshStorage.Key`, and one no other file on the service has: a key another blob of the tenant uses is refused with `{:invalid_storage_key, :taken, key}` before anything is uploaded, so a fixed key such as `\"avatars/\#{user_id}\"` cannot be replaced in place. The check is per tenant while the service's keys are shared, so under multitenancy the key must contain the tenant.",
      required: false
    ],
    max_size: [
      type: {:custom, __MODULE__, :validate_max_size, []},
      doc:
        "The largest file the attachment takes: a positive integer of bytes, `{amount, unit}` with the unit `:byte`, `:kilobyte`, `:megabyte` or `:gigabyte` (steps of 1,000), or `:infinity` for no limit. Without it the limit is `config :ash_storage, default_max_size:`, read each time a file is checked, which is `{50, :megabyte}` unless configured. A larger file is refused with an `Ash.Error.Changes.InvalidArgument` before it reaches the service.",
      required: false
    ]
  ]

  @doc false
  def validate_max_size(value) do
    case AshStorage.Pipeline.Rules.size(value) do
      {:ok, bytes} ->
        {:ok, bytes}

      :error ->
        {:error,
         "max_size must be #{AshStorage.Pipeline.Rules.size_forms()}, got: #{inspect(value)}"}
    end
  end

  @doc false
  def normalize_analyzers(analyzer_defs) do
    Enum.map(analyzer_defs, &AshStorage.AnalyzerDefinition.normalize/1)
  end

  def has_one_schema, do: @shared_schema

  def has_many_schema do
    @shared_schema ++
      [
        sort: [
          type: :any,
          doc:
            "A sort statement to be applied when the relationship is loaded. e.g. `sort: created_at: :desc`"
        ]
      ]
  end
end
