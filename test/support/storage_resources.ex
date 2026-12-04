defmodule AshStorage.Test.StorageResources do
  @moduledoc false
  # Defines a blob resource, `Blob`, and an attachment resource, `Attachment`,
  # under the calling module.
  #
  # Options:
  #
  #   * `:data_layer` - `:ets` (default) or `:postgres`, on the tables
  #     `storage_blobs` and `storage_attachments` of `AshStorage.TestRepo`
  #   * `:domain` - default `AshStorage.Test.OpenDomain`
  #   * `:multitenancy` - `nil`, `:context` (ETS only), or `:attribute` (on
  #     `:org_id`)
  #   * `:policies` - `nil`; `:actor` for `authorize_if actor_present()`;
  #     `:deny`, where the rows allow nothing but the library's calls; or
  #     `:through_host`, which is `:deny` plus reads through the host record
  #     (needs `:attachments`)
  #   * `:attachment_policies` - the attachment resource's, when they differ
  #     from `:policies`
  #   * `:host` - the host resource of `belongs_to_resource :post`
  #   * `:hosts` - `[{record_type, resource}]` for a polymorphic attachment
  #     resource (ETS only), one `host` entry each; used instead of `:host`
  #   * `:attachments` - the host's attachment names, for `:through_host`
  #   * `:blob` - an existing blob resource: only `Attachment` is defined
  #   * `:attachment` - `false` defines only `Blob`
  #   * `:oban` - Postgres only: `false` (default), or a keyword list with
  #     `:triggers` (from `:purge_blob`, `:run_pending_variants`,
  #     `:run_pending_analyzers`), `:max_attempts` (default 3) and
  #     `:actor_persister`. Each trigger has a queue and module names
  #     derived from the blob resource's name. With policies, AshOban's calls
  #     are allowed.

  @conditions [
    purge_blob: :pending_purge,
    run_pending_variants: :pending_variants,
    run_pending_analyzers: :pending_analyzers
  ]

  defmacro __using__(opts) do
    parent = __CALLER__.module
    attachment = Module.concat(parent, Attachment)

    {blob, define_blob?} =
      case Keyword.fetch(opts, :blob) do
        {:ok, blob} -> {Macro.expand(blob, __CALLER__), false}
        :error -> {Module.concat(parent, Blob), true}
      end

    data_layer = Keyword.get(opts, :data_layer, :ets)
    domain = Keyword.get(opts, :domain, AshStorage.Test.OpenDomain)
    multitenancy = Keyword.get(opts, :multitenancy)
    policies = Keyword.get(opts, :policies)
    attachment_policies = Keyword.get(opts, :attachment_policies, policies)
    host = opts |> Keyword.get(:host) |> Macro.expand(__CALLER__)
    hosts = Keyword.get(opts, :hosts, [])
    define_attachment? = Keyword.get(opts, :attachment, true)
    attachments = Keyword.get(opts, :attachments, [])
    oban = Keyword.get(opts, :oban, false)

    blob_def =
      if define_blob? do
        quote do
          defmodule unquote(blob) do
            @moduledoc false
            use Ash.Resource,
              domain: unquote(domain),
              data_layer: unquote(data_layer_module(data_layer)),
              authorizers: unquote(authorizers(policies)),
              extensions: unquote(blob_extensions(oban))

            unquote(storage(data_layer, "storage_blobs"))
            unquote(tenancy(multitenancy))
            unquote(blob_policies(policies, blob, attachment, oban))

            blob do
            end

            unquote(triggers(oban, blob))

            attributes do
              uuid_primary_key :id
              unquote(org_id(multitenancy, data_layer))
            end
          end
        end
      end

    owners =
      if host do
        quote do: belongs_to_resource(:post, unquote(host))
      else
        for {record_type, resource} <- hosts do
          quote do: host(unquote(record_type), unquote(resource))
        end
      end

    attachment_def =
      if define_attachment? do
        quote do
          defmodule unquote(attachment) do
            @moduledoc false
            use Ash.Resource,
              domain: unquote(domain),
              data_layer: unquote(data_layer_module(data_layer)),
              authorizers: unquote(authorizers(attachment_policies)),
              extensions: [AshStorage.AttachmentResource]

            unquote(storage(data_layer, "storage_attachments"))
            unquote(tenancy(multitenancy))
            unquote(attachment_policies(attachment_policies, host, attachments))

            attachment do
              blob_resource(unquote(blob))
              unquote_splicing(List.wrap(owners))
            end

            attributes do
              uuid_primary_key :id
              unquote(org_id(multitenancy, data_layer))
            end
          end
        end
      end

    quote do
      unquote(blob_def)
      unquote(attachment_def)
    end
  end

  defp data_layer_module(:ets), do: Ash.DataLayer.Ets
  defp data_layer_module(:postgres), do: AshPostgres.DataLayer

  defp authorizers(nil), do: []
  defp authorizers(_policies), do: [Ash.Policy.Authorizer]

  defp blob_extensions(false), do: [AshStorage.BlobResource]
  defp blob_extensions(_oban), do: [AshStorage.BlobResource, AshOban]

  defp storage(:ets, _table) do
    quote do
      ets do
        private? true
      end
    end
  end

  defp storage(:postgres, table) do
    quote do
      postgres do
        table unquote(table)
        repo(AshStorage.TestRepo)
      end
    end
  end

  defp triggers(false, _blob), do: nil

  defp triggers(oban, blob) do
    max_attempts = Keyword.get(oban, :max_attempts, 3)
    persister = Keyword.get(oban, :actor_persister)
    queue_prefix = blob |> inspect() |> String.replace(".", "") |> Macro.underscore()

    triggers =
      for name <- Keyword.fetch!(oban, :triggers) do
        condition = Keyword.fetch!(@conditions, name)
        camelized = Macro.camelize(to_string(name))

        persister_option =
          if persister do
            quote do: actor_persister(unquote(persister))
          end

        quote do
          trigger unquote(name) do
            action unquote(name)
            read_action :read
            where expr(^ref(unquote(condition)) == true)
            unquote(persister_option)
            scheduler_cron("* * * * *")
            max_attempts(unquote(max_attempts))
            queue(unquote(:"#{queue_prefix}_#{name}"))
            scheduler_module_name(unquote(Module.concat(blob, "#{camelized}Scheduler")))
            worker_module_name(unquote(Module.concat(blob, "#{camelized}Worker")))
          end
        end
      end

    quote do
      oban do
        triggers do
          (unquote_splicing(triggers))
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
  def org_id(multitenancy, data_layer \\ :ets)

  def org_id(:attribute, :ets) do
    quote do
      attribute :org_id, :uuid, allow_nil?: false, public?: true
    end
  end

  def org_id(:attribute, :postgres) do
    quote do
      attribute :org_id, :string, allow_nil?: false, public?: true
    end
  end

  def org_id(_multitenancy, _data_layer), do: nil

  # AshOban reads the blobs a trigger runs on; with policies, those reads need
  # its bypass
  defp oban_bypass(false), do: nil

  defp oban_bypass(_oban) do
    quote do
      bypass AshOban.Checks.AshObanInteraction do
        authorize_if always()
      end
    end
  end

  defp blob_policies(nil, _blob, _attachment, _oban), do: nil

  defp blob_policies(:through_host, blob, attachment, oban) do
    quote do
      policies do
        bypass AshStorage.Checks.AshStorageInteraction do
          authorize_if always()
        end

        unquote(oban_bypass(oban))

        policy action_type(:read) do
          authorize_if accessing_from(unquote(attachment), :blob)
          authorize_if accessing_from(unquote(blob), :variants)
        end
      end
    end
  end

  defp blob_policies(:deny, _blob, _attachment, oban) do
    quote do
      policies do
        bypass AshStorage.Checks.AshStorageInteraction do
          authorize_if always()
        end

        unquote(oban_bypass(oban))
      end
    end
  end

  defp blob_policies(:actor, _blob, _attachment, oban) do
    quote do
      policies do
        unquote(oban_bypass(oban))

        policy always() do
          authorize_if actor_present()
        end
      end
    end
  end

  defp attachment_policies(nil, _host, _attachments), do: nil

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

  defp attachment_policies(:deny, _host, _attachments) do
    quote do
      policies do
        bypass AshStorage.Checks.AshStorageInteraction do
          authorize_if always()
        end
      end
    end
  end

  defp attachment_policies(:actor, _host, _attachments) do
    quote do
      policies do
        policy always() do
          authorize_if actor_present()
        end
      end
    end
  end
end
