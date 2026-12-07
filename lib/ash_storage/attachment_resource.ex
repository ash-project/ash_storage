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

  ## What it adds

  - the attributes `name`, public and not writable; and, private and not
    writable, `blob_id`, `single`, `inserted_at`, the foreign key of each
    `belongs_to_resource`, or `record_type` and `record_id` when there is none
    (polymorphic);
  - an identity per owner that allows one row per record and name of a
    `has_one_attached`;
  - the relationships `blob` and one `belongs_to` per `belongs_to_resource`;
  - the actions below, and a primary `:read` when the resource declares none;
  - a module `AshStorage.Registry.Attachments.<YourResource>`, which names this
    resource and its blob resource.

  That module is how the blob resource finds the rows that reference its
  blobs, so that a blob is kept while any attachment resource still has a row
  for it. Nothing has to be listed on the blob resource or in a domain, and a
  release needs nothing extra: the module is compiled with this resource and
  goes when it does. A host's `blob_resource` has to be the one its
  `attachment_resource` names; a host with a mismatched pair does not
  compile.

  [Database](database.md) describes each attribute and identity, the primary
  `:read`, and what differs on a data layer without unique indexes (ETS,
  Mnesia).

  ## Actions

  AshStorage calls these itself; call `AshStorage.Operations` and the host's
  actions instead. They accept no input. A resource that declares an action
  under one of these names does not compile.

  - `:create_attachment` (create)
  - `:read_attachments` (read)
  - `:destroy_attachment` (destroy)

  None of them is primary.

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
