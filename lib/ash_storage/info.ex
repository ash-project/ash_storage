defmodule AshStorage.Info do
  @moduledoc """
  Introspection helpers for `AshStorage`.

  `attachments/1` and its kin return the definitions of a resource's
  attachments as structs. Of their fields, these are stable in 1.x:

  - `name` - the attachment's name
  - `type` - `:one` for `has_one_attached`, `:many` for `has_many_attached`
  - `service` - the service it names, or `nil`; see
    `service_for_attachment/2`
  - `dependent` - what happens to its files when the record is destroyed
  - `max_size` - as declared, or `nil`; see `max_size/1`
  - `content_types` - as declared, or `nil`
  - `variants` and `analyzers` - lists of structs whose `name` is stable

  The other fields, and the structs' modules, are internal and may change.
  """
  use Spark.InfoGenerator, extension: AshStorage, sections: [:storage]

  @doc """
  The blob resource of `resource`, which its attachment resource names, or
  `:error`. See `storage_blob_resource!/1`.
  """
  @spec storage_blob_resource(module() | map()) :: {:ok, module()} | :error
  def storage_blob_resource(resource) do
    with {:ok, attachment_resource} <- storage_attachment_resource(resource),
         do: Spark.Dsl.Extension.fetch_opt(attachment_resource, [:attachment], :blob_resource)
  end

  @doc """
  The blob resource of `resource`, which its attachment resource names.
  Raises where `resource` has no `storage` section.
  """
  @spec storage_blob_resource!(module() | map()) :: module()
  def storage_blob_resource!(resource) do
    resource
    |> storage_attachment_resource!()
    |> Spark.Dsl.Extension.get_opt([:attachment], :blob_resource)
  end

  @typedoc "An attachment's definition; the module documents its stable fields."
  @type attachment :: struct()

  @doc "All attachment definitions on the resource; see the stable fields above"
  def attachments(resource) do
    resource
    |> storage()
    |> Enum.filter(&match?(%AshStorage.AttachmentDefinition{}, &1))
  end

  @doc "All has_one_attached definitions on the resource"
  def has_one_attachments(resource) do
    resource |> attachments() |> Enum.filter(&(&1.type == :one))
  end

  @doc "All has_many_attached definitions on the resource"
  def has_many_attachments(resource) do
    resource |> attachments() |> Enum.filter(&(&1.type == :many))
  end

  @doc "Get a specific attachment by name"
  def attachment(resource, name) do
    case Enum.find(attachments(resource), &(&1.name == name)) do
      nil -> :error
      att -> {:ok, att}
    end
  end

  @doc """
  The size limit of an attachment, in bytes, or `:infinity`: its `max_size`,
  else `config :ash_storage, default_max_size:`, else 50 MB. For a form
  that wants the number, such as a LiveView's `allow_upload/3`.

      {:ok, attachment} = AshStorage.Info.attachment(MyApp.Post, :cover_image)
      AshStorage.Info.max_size(attachment)
      #=> 50_000_000
  """
  @spec max_size(attachment()) :: pos_integer() | :infinity
  def max_size(%AshStorage.AttachmentDefinition{} = attachment),
    do: AshStorage.Pipeline.Rules.max_size(attachment)

  @doc """
  The value that identifies a resource in the `record_type` attribute of a
  polymorphic attachment resource: the record type its `host` entry lists,
  for example `"post"` for `host "post", MyApp.Post`.

  The library writes this value when it attaches a file, and matches on it when
  it loads or looks up attachments. Call this function instead of repeating
  the value, for example when you query the attachment resource directly:

      require Ash.Query

      MyApp.Storage.Attachment
      |> Ash.Query.filter(record_type == ^AshStorage.Info.record_type(MyApp.Post))
      |> Ash.read!()

  Returns `nil` for a host whose attachment resource has a `belongs_to_resource`
  for it, where the foreign key identifies the owner and nothing is stored, and
  for a resource without storage. Before 1.0 the value was the module name; a
  host listed with that value, `host "Elixir.MyApp.Post", MyApp.Post`, keeps it.

  Accepts a resource module or its DSL state.
  """
  @spec record_type(Ash.Resource.t() | Spark.Dsl.t()) :: String.t() | nil
  def record_type(resource_or_dsl) do
    resource =
      if is_atom(resource_or_dsl),
        do: resource_or_dsl,
        else: Spark.Dsl.Extension.get_persisted(resource_or_dsl, :module)

    with {:ok, attachment_resource} <- storage_attachment_resource(resource_or_dsl),
         %{record_type: record_type} <-
           AshStorage.AttachmentResource.Info.host(attachment_resource, resource) do
      record_type
    else
      _ -> nil
    end
  end

  @doc """
  The name of the service an attachment uses: `{:ok, name}`, or `:error`
  when neither the attachment nor the resource names one.

  The attachment's `service` comes first, then the resource's. The name is
  one the blob resource declares; `AshStorage.Services` resolves it.
  """
  @spec service_for_attachment(
          Ash.Resource.t() | Spark.Dsl.t(),
          attachment()
        ) ::
          {:ok, AshStorage.Services.name()} | :error
  def service_for_attachment(resource, attachment) do
    case attachment.service do
      nil -> Spark.Dsl.Extension.fetch_opt(resource, [:storage], :service)
      name -> {:ok, name}
    end
  end

  @doc """
  Where the URLs of an attachment point, `:service` or `:app`: its
  `serve_through`, else the `storage` section's, else `:service`.
  """
  @spec serve_through(Ash.Resource.t(), attachment()) :: :service | :app
  def serve_through(resource, %AshStorage.AttachmentDefinition{} = attachment) do
    attachment.serve_through ||
      Spark.Dsl.Extension.get_opt(resource, [:storage], :serve_through, :service)
  end
end
