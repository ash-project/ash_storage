defmodule AshStorage.Test.StorageResources do
  @moduledoc false
  # Defines a blob resource, `Blob`, and an attachment resource, `Attachment`,
  # under the calling module.
  #
  # Options:
  #
  #   * `:domain` - default `AshStorage.Test.OpenDomain`
  #   * `:multitenancy` - `nil`, `:context`, or `:attribute` (on `:org_id`)
  #   * `:policies` - `nil`; `:actor` for `authorize_if actor_present()`;
  #     `:deny`, where the rows allow nothing but the library's calls; or
  #     `:through_host`, which is `:deny` plus reads through the host record
  #     (needs `:attachments`)
  #   * `:host` - the host resource of `belongs_to_resource :post`; without
  #     it the attachment resource is polymorphic
  #   * `:attachments` - the host's attachment names, for `:through_host`

  defmacro __using__(opts) do
    parent = __CALLER__.module
    blob = Module.concat(parent, Blob)
    attachment = Module.concat(parent, Attachment)

    domain = Keyword.get(opts, :domain, AshStorage.Test.OpenDomain)
    multitenancy = Keyword.get(opts, :multitenancy)
    policies = Keyword.get(opts, :policies)
    host = Keyword.get(opts, :host)
    attachments = Keyword.get(opts, :attachments, [])

    authorizers = if policies, do: [Ash.Policy.Authorizer], else: []
    tenancy = tenancy(multitenancy)
    org_id = org_id(multitenancy)

    belongs_to =
      if host do
        quote do: belongs_to_resource(:post, unquote(host))
      end

    quote do
      defmodule unquote(blob) do
        @moduledoc false
        use Ash.Resource,
          domain: unquote(domain),
          data_layer: Ash.DataLayer.Ets,
          authorizers: unquote(authorizers),
          extensions: [AshStorage.BlobResource]

        ets do
          private? true
        end

        unquote(tenancy)
        unquote(blob_policies(policies, blob, attachment))

        blob do
        end

        attributes do
          uuid_primary_key :id
          unquote(org_id)
        end
      end

      defmodule unquote(attachment) do
        @moduledoc false
        use Ash.Resource,
          domain: unquote(domain),
          data_layer: Ash.DataLayer.Ets,
          authorizers: unquote(authorizers),
          extensions: [AshStorage.AttachmentResource]

        ets do
          private? true
        end

        unquote(tenancy)
        unquote(attachment_policies(policies, host, attachments))

        attachment do
          blob_resource(unquote(blob))
          unquote(belongs_to)
        end

        attributes do
          uuid_primary_key :id
          unquote(org_id)
        end
      end
    end
  end

  @doc false
  def tenancy(nil), do: nil

  def tenancy(:context) do
    quote do
      multitenancy do
        strategy :context
      end
    end
  end

  def tenancy(:attribute) do
    quote do
      multitenancy do
        strategy :attribute
        attribute :org_id
      end
    end
  end

  @doc false
  def org_id(:attribute) do
    quote do
      attribute :org_id, :uuid, allow_nil?: false, public?: true
    end
  end

  def org_id(_multitenancy), do: nil

  defp blob_policies(:through_host, blob, attachment) do
    quote do
      policies do
        bypass AshStorage.Checks.AshStorageInteraction do
          authorize_if always()
        end

        policy action_type(:read) do
          authorize_if accessing_from(unquote(attachment), :blob)
          authorize_if accessing_from(unquote(blob), :variants)
        end
      end
    end
  end

  defp blob_policies(policies, _blob, _attachment), do: storage_policies(policies)

  defp attachment_policies(:through_host, host, attachments) do
    reads =
      for name <- attachments do
        quote do: authorize_if(accessing_from(unquote(host), unquote(name)))
      end

    quote do
      policies do
        bypass AshStorage.Checks.AshStorageInteraction do
          authorize_if always()
        end

        policy action_type(:read) do
          (unquote_splicing(reads))
        end
      end
    end
  end

  defp attachment_policies(policies, _host, _attachments), do: storage_policies(policies)

  defp storage_policies(nil), do: nil

  defp storage_policies(:deny) do
    quote do
      policies do
        bypass AshStorage.Checks.AshStorageInteraction do
          authorize_if always()
        end
      end
    end
  end

  defp storage_policies(:actor) do
    quote do
      policies do
        policy always() do
          authorize_if actor_present()
        end
      end
    end
  end
end
