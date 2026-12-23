defmodule AshStorage.Test.PgHost do
  @moduledoc false
  # Makes the calling module a host on the table `posts` of
  # `AshStorage.TestRepo`, with the attributes `:id` and `:title`.
  #
  # Options:
  #
  #   * `:storage` - the storage resources: a module that holds them as `Blob`
  #     and `Attachment`, or `{blob, attachment}`
  #   * `:attachments` - `has_one_attached` attachments, by name or as
  #     `{name, opts}`
  #   * `:service` - default `:test`
  #   * `:domain` - default `AshStorage.Test.OpenDomain`
  #   * `:multitenancy` - `nil`, or `:attribute` (on `:org_id`)
  #   * `:defaults` - the default actions, by default
  #     `[:read, :destroy, create: [:title]]`
  #   * `:resource` - further options of `use Ash.Resource`
  #
  # What else a host needs goes into the module: a section written there, such
  # as `storage` or `actions`, adds to the one defined here.

  alias AshStorage.Test.StorageResources

  defmacro __using__(opts) do
    {blob, attachment} = storage(Keyword.fetch!(opts, :storage), __CALLER__)
    multitenancy = Keyword.get(opts, :multitenancy)

    resource_opts =
      [
        domain: Keyword.get(opts, :domain, AshStorage.Test.OpenDomain),
        data_layer: AshPostgres.DataLayer,
        extensions: [AshStorage]
      ] ++ Keyword.get(opts, :resource, [])

    attachments =
      for attachment <- Keyword.get(opts, :attachments, []) do
        {name, attachment_opts} =
          if is_atom(attachment), do: {attachment, []}, else: attachment

        quote do: has_one_attached(unquote(name), unquote(attachment_opts))
      end

    quote do
      use Ash.Resource, unquote(resource_opts)

      postgres do
        table "posts"
        repo(AshStorage.TestRepo)
      end

      unquote(StorageResources.tenancy(multitenancy))

      storage do
        service(unquote(Keyword.get(opts, :service, :test)))
        blob_resource(unquote(blob))
        attachment_resource(unquote(attachment))
        unquote_splicing(attachments)
      end

      attributes do
        uuid_primary_key :id
        attribute :title, :string, allow_nil?: false, public?: true
        unquote(StorageResources.org_id(multitenancy, :postgres))
      end

      actions do
        defaults unquote(Keyword.get(opts, :defaults, [:read, :destroy, create: [:title]]))
      end
    end
  end

  defp storage({blob, attachment}, _caller), do: {blob, attachment}

  defp storage(module, caller) do
    module = Macro.expand(module, caller)
    {Module.concat(module, Blob), Module.concat(module, Attachment)}
  end
end
