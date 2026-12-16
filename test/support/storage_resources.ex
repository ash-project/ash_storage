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
  #   * `:global?` - `true` makes the attribute multitenancy of both
  #     resources `global?`, so they can be read without a tenant (default
  #     `false`)
  #   * `:policies` - `nil`; `:actor` for `authorize_if actor_present()`;
  #     `:deny`, where the rows allow nothing but the library's calls; or
  #     `:through_host`, which is `:deny` plus reads through the host record
  #     (needs `:attachments`); or `:host_reads_only`, `:through_host` without
  #     the library's bypass on `Blob`, whose rows then allow no write but one
  #     that skips authorization
  #   * `:attachment_policies` - the attachment resource's, when they differ
  #     from `:policies`
  #   * `:host` - the host resource of `belongs_to_resource :post`
  #   * `:hosts` - `[{record_type, resource}]` for a polymorphic attachment
  #     resource (ETS only), one `host` entry each; used instead of `:host`
  #   * `:attachments` - the host's attachment names, for `:through_host`
  #   * `:primary_read` - `nil` (default), where the library adds its fallback
  #     primary read; or `:nothing`, a primary read on both resources that
  #     returns no rows, for showing that the library does not read through it
  #   * `:blob` - an existing blob resource: only `Attachment` is defined
  #   * `:blob_key` - `Blob`'s primary key: its type, `:uuid` (default),
  #     `:string` or `:integer`, each generated on create, as the attribute
  #     `:id`; or `{name, type}` for another name
  #   * `:tables` - Postgres only: `{blob_table, attachment_table}`, default
  #     `{"storage_blobs", "storage_attachments"}`
  #   * `:attachment` - `false` defines only `Blob`
  #   * `:signing_secret` - `Blob`'s `signing_secret`, by default the one
  #     `AshStorage.Test.Helpers.signing_secret/0` returns; `nil` leaves it out
  #   * `:grace_period` - `Blob`'s `grace_period`, default the library's
  #   * `:base_url` - `Blob`'s `base_url`, default none
  #   * `:app_url_lifetime` - `Blob`'s `app_url_lifetime`, default the library's
  #   * `:services` - services `Blob` declares, `[name: {module, opts}]`, in
  #     addition to `:test` (`AshStorage.Service.Test`), `:refusing`
  #     (`AshStorage.Test.RefusingUploadService`) and `:failing_delete`
  #     (`AshStorage.Test.FailingDeleteService`); a name given here replaces
  #     the default of that name
  #   * `:oban` - Postgres only: `false` (default), or a keyword list with
  #     `:triggers` (from `:purge_blob`, `:generate_variant`,
  #     `:run_pending_analyzers`, `:sweep_blob`, each the trigger's name, on the generated
  #     action it maps to), `:max_attempts` (default 3),
  #     `:actor_persister` and `:read_action` (default `:read_blobs`; `nil`
  #     leaves it out, so the triggers read through the primary read). Each
  #     trigger has a queue and module names
  #     derived from the blob resource's name. With policies, AshOban's calls
  #     are allowed.

  # Each trigger, named after its action, and the attribute and value its
  # `where` matches, or the calculation it is
  @triggers [
    purge_blob: {:state, :purging},
    generate_variant: :variant_due,
    run_pending_analyzers: {:pending_analyzers, true},
    sweep_blob: :sweepable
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
    global? = Keyword.get(opts, :global?, false)
    policies = Keyword.get(opts, :policies)
    attachment_policies = Keyword.get(opts, :attachment_policies, policies)
    host = opts |> Keyword.get(:host) |> Macro.expand(__CALLER__)
    hosts = Keyword.get(opts, :hosts, [])
    define_attachment? = Keyword.get(opts, :attachment, true)
    attachments = Keyword.get(opts, :attachments, [])
    oban = Keyword.get(opts, :oban, false)

    signing_secret =
      Keyword.get(opts, :signing_secret, "ash-storage-test-signing-secret-0123456789")

    grace_period = Keyword.get(opts, :grace_period)
    base_url = Keyword.get(opts, :base_url)
    app_url_lifetime = Keyword.get(opts, :app_url_lifetime)
    services = services(Keyword.get(opts, :services, []))
    blob_key = blob_key(Keyword.get(opts, :blob_key, :uuid))

    {blob_table, attachment_table} =
      Keyword.get(opts, :tables, {"storage_blobs", "storage_attachments"})

    primary_read = primary_read(Keyword.get(opts, :primary_read))

    blob_def =
      if define_blob? do
        quote do
          defmodule unquote(blob) do
            @moduledoc false
            use Ash.Resource,
              domain: unquote(domain),
              data_layer: unquote(data_layer_module(data_layer)),
              authorizers: unquote(authorizers(policies)),
              extensions: unquote(blob_extensions(oban)),
              primary_read_warning?: unquote(is_nil(primary_read))

            unquote(storage(data_layer, blob_table))
            unquote(tenancy(multitenancy, global?))
            unquote(blob_policies(policies, blob, attachment, oban))

            blob do
              unquote(signing_secret_option(signing_secret))
              unquote(grace_period_option(grace_period))
              unquote(base_url_option(base_url))
              unquote(app_url_lifetime_option(app_url_lifetime))
            end

            unquote(services)

            unquote(triggers(oban, blob))
            unquote(primary_read)

            attributes do
              unquote(blob_key)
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
              extensions: [AshStorage.AttachmentResource],
              primary_read_warning?: unquote(is_nil(primary_read))

            unquote(storage(data_layer, attachment_table))
            unquote(tenancy(multitenancy, global?))
            unquote(attachment_policies(attachment_policies, host, attachments))

            attachment do
              blob_resource(unquote(blob))
              unquote_splicing(List.wrap(owners))
            end

            unquote(primary_read)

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

  @default_services [
    test: quote(do: {AshStorage.Service.Test, []}),
    refusing: quote(do: {AshStorage.Test.RefusingUploadService, []}),
    failing_delete: quote(do: {AshStorage.Test.FailingDeleteService, []})
  ]

  defp services(given) do
    entries =
      for {name, definition} <- Keyword.merge(@default_services, given) do
        quote do: service(unquote(name), unquote(definition))
      end

    quote do
      services do
        (unquote_splicing(entries))
      end
    end
  end

  defp primary_read(nil), do: nil

  defp primary_read(:nothing) do
    quote do
      actions do
        read :read do
          primary? true
          filter expr(false)
        end
      end
    end
  end

  defp blob_key(type) when is_atom(type), do: blob_key({:id, type})

  defp blob_key({name, :uuid}), do: quote(do: uuid_primary_key(unquote(name)))

  defp blob_key({name, :string}) do
    quote do
      attribute unquote(name), :string,
        primary_key?: true,
        allow_nil?: false,
        default: &AshStorage.Test.StorageResources.string_id/0
    end
  end

  defp blob_key({name, :integer}) do
    quote do
      attribute unquote(name), :integer,
        primary_key?: true,
        allow_nil?: false,
        default: &AshStorage.Test.StorageResources.integer_id/0
    end
  end

  @doc false
  def string_id, do: "blob_" <> Ash.UUID.generate()

  @doc false
  def integer_id, do: System.unique_integer([:positive])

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

  defp base_url_option(nil), do: nil
  defp base_url_option(url), do: quote(do: base_url(unquote(url)))

  defp app_url_lifetime_option(nil), do: nil

  defp app_url_lifetime_option(lifetime),
    do: quote(do: app_url_lifetime(unquote(Macro.escape(lifetime))))

  defp grace_period_option(nil), do: nil
  defp grace_period_option(period), do: quote(do: grace_period(unquote(period)))

  defp signing_secret_option(nil), do: nil
  defp signing_secret_option(secret), do: quote(do: signing_secret(unquote(secret)))

  defp triggers(false, _blob), do: nil

  defp triggers(oban, blob) do
    max_attempts = Keyword.get(oban, :max_attempts, 3)
    persister = Keyword.get(oban, :actor_persister)
    read_action = Keyword.get(oban, :read_action, :read_blobs)
    queue_prefix = blob |> inspect() |> String.replace(".", "") |> Macro.underscore()

    triggers =
      for name <- Keyword.fetch!(oban, :triggers) do
        where =
          case Keyword.fetch!(@triggers, name) do
            {attribute, value} ->
              quote do: where(expr(^ref(unquote(attribute)) == unquote(value)))

            # a bare name, as `where expr(sweepable)` is written in a resource
            calculation ->
              quote do: where(expr(unquote(Macro.var(calculation, nil))))
          end

        camelized = Macro.camelize(to_string(name))

        persister_option =
          if persister do
            quote do: actor_persister(unquote(persister))
          end

        read_action_option =
          if read_action do
            quote do: read_action(unquote(read_action))
          end

        quote do
          trigger unquote(name) do
            action unquote(name)
            unquote(read_action_option)
            unquote(where)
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
  def tenancy(:attribute, true) do
    quote do
      multitenancy do
        strategy :attribute
        attribute :org_id
        global? true
      end
    end
  end

  def tenancy(multitenancy, _global?), do: tenancy(multitenancy)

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

  defp blob_policies(:host_reads_only, blob, attachment, oban) do
    quote do
      policies do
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

  defp attachment_policies(:host_reads_only, host, attachments),
    do: attachment_policies(:through_host, host, attachments)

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
