defmodule AshStorage.AttachmentResource do
  @moduledoc """
  A Spark extension for configuring an attachment resource.

  Apply this extension to a resource that will store attachment records
  (the join between your domain records and blobs).

  ## Usage

  With proper foreign keys (recommended):

      defmodule MyApp.Storage.PostAttachment do
        use Ash.Resource,
          domain: MyApp.Storage,
          data_layer: AshPostgres.DataLayer,
          extensions: [AshStorage.AttachmentResource]

        postgres do
          table "post_attachments"
          repo MyApp.Repo
        end

        attachment do
          blob_resource MyApp.Storage.Blob
          belongs_to_resource :post, MyApp.Post
        end
      end

  Without foreign keys (polymorphic, shared table), listing every host
  resource with the value stored in its rows' `record_type`:

      defmodule MyApp.Storage.Attachment do
        use Ash.Resource,
          domain: MyApp.Storage,
          data_layer: AshPostgres.DataLayer,
          extensions: [AshStorage.AttachmentResource]

        postgres do
          table "storage_attachments"
          repo MyApp.Repo
        end

        attachment do
          blob_resource MyApp.Storage.Blob
          host "post", MyApp.Post
          host "comment", MyApp.Comment
        end
      end

  A host that uses a polymorphic attachment resource without being listed there
  does not compile. An attachment resource has `host` entries or
  `belongs_to_resource` entries, not both; within one, every record type and
  every resource appears once.

  ## Attributes

  Always added:
  - `name` (string, required) - attachment name (e.g. "avatar"); public, not
    writable
  - `inserted_at` - private, unless the resource declares an attribute of that
    name
  - `blob_id` - of the type of the blob resource's primary key; private, not
    writable
  - `single` (boolean) - `true` on the row of a `has_one_attached`, `nil` on
    the rows of a `has_many_attached`; private, not writable

  An identity per owner allows one row per record and name of a
  `has_one_attached`: `:unique_single_<name>` on `<name>_id`, `name` and
  `single` for each `belongs_to_resource`, or `:unique_single_record` on
  `record_type`, `record_id`, `name` and `single`. Under multitenancy they are
  per tenant. On a data layer without unique indexes (ETS, Mnesia), Ash checks
  them in a `before_action` hook through the primary read, so a primary read
  that hides rows hides them from the check, and an update action you declare
  on the resource needs `require_atomic? false`.

  When no `belongs_to_resource` is declared (polymorphic mode), private and
  not writable:
  - `record_type` (string, required) - the owning resource's record type, as
    its `host` entry lists it; see `AshStorage.Info.record_type/1`
  - `record_id` (string, required) - the key of the owning record as text; the
    host's relationship casts its key to text to match it, so the host's key
    must be a UUID, an integer or a string

  The foreign keys of `blob` and of each `belongs_to_resource` are private and
  not writable too; the relationships are public.

  ## Relationships

  Always added:
  - `blob` (belongs_to) - reference to the blob resource

  Per `belongs_to_resource` declaration:
  - A `belongs_to` relationship to the specified resource

  ## Actions

  AshStorage calls these itself; call `AshStorage.Operations` and the host's
  actions instead. They accept no input. A resource that declares an action
  under one of these names does not compile.

  - `:create_attachment` (create)
  - `:read_attachments` (read)
  - `:destroy_attachment` (destroy)

  None of them is primary. When the resource declares no primary read, a
  primary `:read` with the pagination of `defaults [:read]` is added, so that
  `Ash.read/2`, `Ash.get/3` and loads work;
  a primary read you declare, or `defaults [:read]`, replaces it. A
  non-primary read named `:read` on a resource without a primary read does not
  compile.

  For policies on an attachment resource, and for what its `url` calculation
  and the host's URL calculations return to readers those policies refuse, see
  [Authorization and multitenancy](authorization.md).
  """

  # The entity structs are in separate files, so that reading them does
  # not depend on this module and its transformers
  alias AshStorage.AttachmentResource.{BelongsToResource, Host}

  @host %Spark.Dsl.Entity{
    name: :host,
    args: [:record_type, :resource],
    describe: """
    Declares a host resource of a polymorphic attachment resource, and the record
    type stored in the `record_type` of its attachment rows.
    """,
    examples: [
      ~s(host "post", MyApp.Post),
      ~s(host "Elixir.MyApp.Post", MyApp.Post)
    ],
    schema: [
      record_type: [
        type: :string,
        required: true,
        doc: "The value stored in `record_type` for this host's attachment rows."
      ],
      resource: [
        type: :module,
        required: true,
        doc: "The host resource."
      ]
    ],
    # Listing a host does not make the attachment resource depend on it at
    # compile time; the host depends on the attachment resource instead
    no_depend_modules: [:resource],
    target: Host
  }

  @belongs_to_resource %Spark.Dsl.Entity{
    name: :belongs_to_resource,
    args: [:name, :resource],
    describe:
      "Declares a belongs_to relationship to a parent resource, creating a proper foreign key.",
    examples: [
      "belongs_to_resource :post, MyApp.Post",
      "belongs_to_resource :post, MyApp.Post, attribute_type: :integer"
    ],
    schema: [
      name: [
        type: :atom,
        required: true,
        doc: "The name of the relationship."
      ],
      resource: [
        type: :module,
        required: true,
        doc: "The parent resource module."
      ],
      attribute_type: [
        type: :any,
        required: false,
        doc:
          "The type of the generated FK attribute. Defaults to `:uuid`. Set to `:integer` if the parent resource uses `integer_primary_key`."
      ]
    ],
    no_depend_modules: [:resource],
    target: BelongsToResource
  }

  @attachment %Spark.Dsl.Section{
    name: :attachment,
    describe: "Configuration for the attachment resource.",
    schema: [
      blob_resource: [
        type: :module,
        required: true,
        doc: "The blob resource module to reference."
      ]
    ],
    entities: [@belongs_to_resource, @host]
  }

  use Spark.Dsl.Extension,
    sections: [@attachment],
    transformers: [AshStorage.AttachmentResource.Transformers.SetupAttachment]
end
