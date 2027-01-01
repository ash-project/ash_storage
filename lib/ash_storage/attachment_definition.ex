defmodule AshStorage.AttachmentDefinition do
  @moduledoc false
  # Represents a configured attachment on a resource
  defstruct [
    :name,
    :type,
    :service,
    :dependent,
    :path,
    :sort,
    :max_size,
    :content_types,
    :serve_through,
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
    serve_through: [
      type: {:one_of, [:service, :app]},
      doc:
        "Where the attachment's URLs point: `:service`, at the URL of the blob's service, or `:app`, at `AshStorage.Plug.Blobs` under the blob resource's `base_url`. Overrides the resource's `serve_through`, whose documentation says what `:service` gives for a service that makes no URLs. See the serving guide.",
      required: false
    ],
    dependent: [
      type: {:one_of, [:purge, :detach, false]},
      doc:
        "What to do with the attachment when the parent record is destroyed. `:purge` removes the record's attachment rows and purges their blobs and files, keeping a blob that another record still references; `:detach` removes the attachment rows and keeps the blobs; `false` does nothing, and the attachment's foreign key to its owner decides. A soft destroy does nothing either way.",
      default: :purge
    ],
    path: [
      type: {:fun, 2},
      doc:
        "Specify a path for the key. Accepts a 2-arity function `fn ctx, changeset -> ...`. The changeset is `nil` for direct uploads, which have no parent action, so use `ctx.actor` and `ctx.tenant` for a path that works in both. Without a path, the key is a generated one, after the tenant and a slash when there is a tenant. The result must be a valid storage key, see `AshStorage.Key`, and one no other file on the service has: a key another blob of the tenant uses is refused with `AshStorage.Error.Invalid`, reason `:taken`, before anything is uploaded, so a fixed key such as `\"avatars/\#{user_id}\"` cannot be replaced in place. The check is per tenant while the service's keys are shared, so under multitenancy the key must contain the tenant.",
      required: false
    ],
    max_size: [
      type: {:custom, __MODULE__, :validate_max_size, []},
      doc:
        "The largest file the attachment takes: a positive integer of bytes, `{amount, unit}` with the unit `:byte`, `:kilobyte`, `:megabyte` or `:gigabyte` (steps of 1,000), or `:infinity` for no limit. Without it the limit is `config :ash_storage, default_max_size:`, read each time a file is checked, which is `{50, :megabyte}` unless configured. A larger file is refused with an `Ash.Error.Changes.InvalidArgument` before it reaches the service. See the upload rules guide.",
      required: false
    ],
    content_types: [
      type: {:custom, __MODULE__, :validate_content_types, []},
      doc:
        "The content types the attachment takes, a list of media types such as `[\"image/png\", \"image/jpeg\"]`. A file's type is compared after trimming, lower-casing and dropping its parameters, so `\"text/plain; charset=utf-8\"` is `\"text/plain\"`. The type is the one the caller declares; the bytes are not inspected. Wildcards such as `\"image/*\"` are not supported. Without it the attachment takes any type; an empty list does not compile. A file of another type is refused with an `Ash.Error.Changes.InvalidArgument` before it reaches the service. See the upload rules guide.",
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
  def validate_content_types(value), do: AshStorage.Pipeline.Rules.content_types(value)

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
            "The sort of the attachment rows when the relationship is loaded, as an Ash sort over the attachment resource, e.g. `sort: [inserted_at: :desc]`."
        ]
      ]
  end
end
