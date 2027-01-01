defmodule AshStorage do
  @moduledoc """
  An Ash extension for adding file attachments to a resource.

  AshStorage provides a consistent interface for uploading, storing, and managing
  file attachments on Ash resources. It supports several storage services
  (local disk, S3, Azure Blob Storage, and a Mirror that keeps a file in
  more than one of them), services you write with `AshStorage.Service`, and
  per-environment configuration.

  ## Getting started

  1. Create a blob resource with `AshStorage.BlobResource`
  2. Create an attachment resource with `AshStorage.AttachmentResource`
  3. Add `AshStorage` to your host resource and declare attachments

  ## Usage

      defmodule MyApp.Post do
        use Ash.Resource,
          extensions: [AshStorage]

        storage do
          service :primary
          attachment_resource MyApp.Storage.Attachment

          has_one_attached :cover_image do
            analyzer :dimensions, {MyApp.ImageDimensions, format: :png}, analyze: :oban
          end

          has_many_attached :documents
        end
      end

  ## Services

  A host names its storage service, `service :primary`, and an attachment
  can name another, `has_one_attached :avatar, service: :local`. The names
  are declared, and the services defined, on the blob resource; see
  `AshStorage.Services`. To use another service in an environment, such as
  `AshStorage.Service.Test` in tests, define the name differently in that
  environment's configuration:

      # config/test.exs
      config :my_app, MyApp.Storage.Blob,
        services: [primary: {AshStorage.Service.Test, []}]

  ## Core modules

  - `AshStorage` — DSL extension for host resources
  - `AshStorage.BlobResource` — DSL extension for blob metadata resources
  - `AshStorage.AttachmentResource` — DSL extension for attachment join resources
  - `AshStorage.Operations` — Functions for attaching, detaching, and purging files
  - `AshStorage.Service` — Behaviour for storage backends
  - `AshStorage.Key` — The rules for storage keys
  """

  alias AshStorage.AnalyzerDefinition
  alias AshStorage.AttachmentDefinition
  alias AshStorage.VariantDefinition

  @analyzer %Spark.Dsl.Entity{
    name: :analyzer,
    args: [:name, {:optional, :module}],
    describe: """
    Declares an analyzer to run on uploaded files for this attachment. An
    analyzer has a name, unique within the attachment; without one it is
    named after its module's last segment.
    """,
    examples: [
      "analyzer MyApp.FileInfo",
      "analyzer :dimensions, {MyApp.ImageDimensions, format: :png}, analyze: :oban"
    ],
    schema: AnalyzerDefinition.schema(),
    target: AnalyzerDefinition,
    transform: {AnalyzerDefinition, :transform, []}
  }

  @variant %Spark.Dsl.Entity{
    name: :variant,
    args: [:name, :module],
    describe: "Declares a named variant transformation for this attachment.",
    examples: [
      "variant :thumbnail, {MyApp.ImageResize, width: 200, height: 200}, generate: :eager",
      "variant :hero, {MyApp.ImageResize, width: 1200, format: :jpg}, generate: :eager",
      "variant :pdf_preview, MyApp.PdfThumbnail, generate: :oban"
    ],
    schema: VariantDefinition.schema(),
    target: VariantDefinition
  }

  @has_one_attached %Spark.Dsl.Entity{
    name: :has_one_attached,
    args: [:name],
    describe: "Declares a single file attachment on this resource.",
    examples: [
      "has_one_attached :avatar",
      "has_one_attached :cover_image, service: :local"
    ],
    schema: AttachmentDefinition.has_one_schema(),
    target: AttachmentDefinition,
    auto_set_fields: [type: :one],
    entities: [
      analyzers: [@analyzer],
      variants: [@variant]
    ]
  }

  @has_many_attached %Spark.Dsl.Entity{
    name: :has_many_attached,
    args: [:name],
    describe: "Declares a collection of file attachments on this resource.",
    examples: [
      "has_many_attached :documents",
      "has_many_attached :photos, dependent: :detach"
    ],
    schema: AttachmentDefinition.has_many_schema(),
    target: AttachmentDefinition,
    auto_set_fields: [type: :many],
    entities: [
      analyzers: [@analyzer],
      variants: [@variant]
    ]
  }

  @storage %Spark.Dsl.Section{
    name: :storage,
    describe: "Configure file storage and attachments for this resource.",
    imports: [AshStorage.Removed.Storage],
    schema: [
      service: [
        type: :atom,
        doc:
          "The name of the storage service for the attachments of this resource, one the blob resource declares in its `services` section. An attachment's `service` overrides it.",
        required: false
      ],
      serve_through: [
        type: {:one_of, [:service, :app]},
        default: :service,
        doc:
          "Where the URLs of the attachments of this resource point: `:service` (default), at the URL of the blob's service, or `:app`, at `AshStorage.Plug.Blobs` under the blob resource's `base_url`. With `:service`, a blob whose service makes no URLs gets the application's URL when the blob resource has a `base_url`. An attachment's `serve_through` overrides it. See the serving guide.",
        required: false
      ],
      attachment_resource: [
        type: :module,
        required: true,
        doc:
          "The attachment resource module (must use `AshStorage.AttachmentResource` extension). The blob resource it names is the one this resource uses."
      ]
    ],
    entities: [
      @has_one_attached,
      @has_many_attached
    ]
  }

  use Spark.Dsl.Extension,
    sections: [@storage],
    imports: [AshStorage.Changes.Builtins],
    transformers: [AshStorage.Transformers.SetupStorage],
    verifiers: [
      AshStorage.Verifiers.ValidateAttachChanges,
      AshStorage.Verifiers.ValidateMultitenancy,
      AshStorage.Verifiers.ValidateService
    ]

  @doc """
  Generate a unique key for storing a file.

  Returns a 56-character lowercase hex string. A key that the library makes
  from it for a file ends in the extension of the file's type as well; see
  `AshStorage.Key.extension/1`.
  """
  def generate_key do
    Base.encode16(:crypto.strong_rand_bytes(28), case: :lower)
  end

  @doc false
  # Resolve the storage key for an attachment during upload.
  #
  # Using the following priority:
  # 1. Use `path` specified on the attachment definition (2-arity function) e.g.
  #
  #        has_one_attached :avatar do
  #          path fn ctx, _changeset ->
  #            "#{ctx.actor.org_id}/#{AshStorage.generate_key()}"
  #          end
  #        end
  #
  # 2. Tenant i.e. "#{tenant_id}/#{key}"
  # 3. Just the randomly generated key
  #
  # The key ends in the extension of `content_type`
  # (`AshStorage.Key.extension/1`), unless the `path` function returned one
  # that has an extension.
  #
  # `changeset` is `nil` when there is no parent action, as in
  # `AshStorage.Operations.prepare_direct_upload/3`. The tenant then comes from the context.
  #
  # Returns `{:ok, key}`, or `{:error, error}` when the key breaks the rules in
  # `AshStorage.Key` or the tenant cannot be used as a key segment. Nothing has
  # been uploaded or created at that point.
  @spec resolve_key(
          AttachmentDefinition.t(),
          AshStorage.Service.Context.t(),
          Ash.Changeset.t() | nil,
          String.t() | nil
        ) ::
          {:ok, String.t()} | {:error, AshStorage.Key.error()}
  def resolve_key(attachment_def, context, changeset, content_type) do
    resolved =
      case attachment_def.path do
        nil ->
          resolve_tenant_key(tenant(context, changeset), context.resource)

        "" ->
          resolve_tenant_key(tenant(context, changeset), context.resource)

        path_fn when is_function(path_fn, 2) ->
          {:ok, path_fn.(context, changeset)}
      end

    # The key is checked before the extension too, which would hide what is
    # wrong with a key such as `covers/`
    with {:ok, key} <- validated(resolved) do
      validated({:ok, AshStorage.Key.put_extension(key, content_type)})
    end
  end

  @doc false
  # Resolve the storage key for a variant from the source blob's key.
  #
  # The variant is stored next to its source: the key is the source key with its
  # last segment replaced by a new generated key, which ends in the extension
  # of `content_type`, the type the variant is expected to have. Returns
  # `{:ok, key}`, or `{:error, error}` when the result breaks the rules in
  # `AshStorage.Key`.
  @spec resolve_variant_key(String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, AshStorage.Key.error()}
  def resolve_variant_key(source_blob_key, content_type) do
    generated = AshStorage.Key.put_extension(generate_key(), content_type)
    segments = source_blob_key |> String.split("/") |> Enum.drop(-1)

    validated({:ok, Enum.join(segments ++ [generated], "/")})
  end

  @doc false
  # The key `resolve_variant_key/2` gave, with the extension of the type the
  # variant turned out to have
  @spec retype_variant_key(String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, AshStorage.Key.error()}
  def retype_variant_key(key, content_type),
    do: validated({:ok, Path.rootname(key) <> AshStorage.Key.extension(content_type)})

  defp validated({:ok, key}) do
    with :ok <- AshStorage.Key.validate(key), do: {:ok, key}
  end

  defp validated({:error, _} = error), do: error

  defp tenant(context, nil), do: context.tenant
  defp tenant(_context, changeset), do: changeset.tenant

  defp resolve_tenant_key(tenant, resource) do
    case tenant_prefix(tenant, resource) do
      "" ->
        {:ok, generate_key()}

      prefix ->
        with :ok <- AshStorage.Key.validate_tenant(prefix) do
          {:ok, prefix <> "/" <> generate_key()}
        end
    end
  end

  defp tenant_prefix(nil, _resource), do: ""
  defp tenant_prefix(tenant, _resource) when is_binary(tenant), do: tenant
  defp tenant_prefix(tenant, resource), do: to_string(Ash.ToTenant.to_tenant(tenant, resource))
end
