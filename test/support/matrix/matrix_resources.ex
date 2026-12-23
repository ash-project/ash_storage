defmodule AshStorage.Test.MatrixResources do
  @moduledoc false
  # Defines `Post` under the calling module, the host the attach matrix runs
  # through, over a blob and an attachment resource (`AshStorage.Test.StorageResources`,
  # with `belongs_to_resource`) defined next to it, or over existing ones.
  # The blob resources defined here have the `base_url` `"/blobs"`: the
  # `:lazy` attachment, whose variant is generated on demand, serves
  # through the application.
  #
  # Options:
  #
  #   * `:storage` - `{blob, attachment}` to use instead of defining them
  #   * `:service` - the name of the host's service (default `:refusing`, the
  #     test service that refuses to upload the content "REFUSE")
  #   * `:services` - passed to `AshStorage.Test.StorageResources`
  #   * `:domain` - default `AshStorage.Test.Domain`
  #   * `:multitenancy` - `nil`, `:context`, or `:attribute` (on `:org_id`, on
  #     all three resources)
  #   * `:policies` - `nil`; `:actor` for `authorize_if actor_present()` on
  #     the blob and the attachment resource; `:deny`, where the blob and the
  #     attachment resource allow nothing but the library's calls and the host
  #     requires an actor; or `:through_host`, which is `:deny` plus reads of
  #     the rows through the host record
  #   * `:primary_read` - passed to `AshStorage.Test.StorageResources`

  @attachments [:doc, :files, :fragile, :plain, :lazy]

  defmacro __using__(opts) do
    parent = __CALLER__.module
    post = Module.concat(parent, Post)

    domain = Keyword.get(opts, :domain, AshStorage.Test.Domain)
    multitenancy = Keyword.get(opts, :multitenancy)
    policies = Keyword.get(opts, :policies)
    primary_read = Keyword.get(opts, :primary_read)
    service = Keyword.get(opts, :service, :refusing)
    services = Keyword.get(opts, :services, [])

    {blob, attachment, storage} =
      case Keyword.fetch(opts, :storage) do
        {:ok, {:{}, _, _} = given} ->
          raise ArgumentError,
                "storage: must be {blob, attachment}, got: #{Macro.to_string(given)}"

        {:ok, {blob, attachment}} ->
          {Macro.expand(blob, __CALLER__), Macro.expand(attachment, __CALLER__), nil}

        :error ->
          {Module.concat(parent, Blob), Module.concat(parent, Attachment),
           quote do
             use AshStorage.Test.StorageResources,
               domain: unquote(domain),
               multitenancy: unquote(multitenancy),
               policies: unquote(policies),
               host: unquote(post),
               attachments: unquote(@attachments),
               primary_read: unquote(primary_read),
               services: unquote(services),
               base_url: "/blobs"
           end}
      end

    tenancy = AshStorage.Test.StorageResources.tenancy(multitenancy)
    org_id = AshStorage.Test.StorageResources.org_id(multitenancy)
    host_policies = host_policies(policies)

    host_authorizers =
      if policies in [:deny, :through_host], do: [Ash.Policy.Authorizer], else: []

    quote do
      unquote(storage)

      defmodule unquote(post) do
        @moduledoc false
        use Ash.Resource,
          domain: unquote(domain),
          data_layer: Ash.DataLayer.Ets,
          authorizers: unquote(host_authorizers),
          extensions: [AshStorage]

        ets do
          private? true
        end

        unquote(tenancy)
        unquote(host_policies)

        storage do
          service(unquote(service))
          blob_resource(unquote(blob))
          attachment_resource(unquote(attachment))

          has_one_attached :doc do
            analyzer(AshStorage.Test.TestAnalyzer)
            analyzer(AshStorage.Test.FailingAnalyzer)
            variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
          end

          has_many_attached :files do
            variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
          end

          # the first variant is made before the second fails
          has_one_attached :fragile do
            variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
            variant(:checked, AshStorage.Test.FailOnMarkerVariant, generate: :eager)
          end

          has_one_attached(:plain)

          has_one_attached :lazy do
            serve_through(:app)
            variant(:upper, AshStorage.Test.UppercaseVariant, generate: :on_demand)
          end
        end

        attributes do
          uuid_primary_key :id
          attribute :slug, :string, allow_nil?: false, public?: true
          unquote(org_id)
        end

        identities do
          identity :unique_slug, [:slug], pre_check_with: unquote(domain)
        end

        actions do
          defaults [:read, :destroy, create: [:slug], update: [:slug]]

          create :create_with_doc do
            accept [:slug]
            argument :doc, :file, allow_nil?: true

            change attach_file(:doc)
          end

          create :upsert_with_doc do
            accept [:slug]
            upsert? true
            upsert_identity :unique_slug
            argument :doc, :file, allow_nil?: true

            change attach_file(:doc)
          end

          for name <- [:doc, :files, :fragile, :plain] do
            update :"update_#{name}" do
              require_atomic? false
              argument name, :file, allow_nil?: true

              change attach_file(name)
            end
          end

          create :create_with_doc_blob do
            accept [:slug]
            argument :doc_blob_id, :string, allow_nil?: true

            change attach_blob(:doc, argument: :doc_blob_id)
          end

          create :upsert_with_doc_blob do
            accept [:slug]
            upsert? true
            upsert_identity :unique_slug
            argument :doc_blob_id, :string, allow_nil?: true

            change attach_blob(:doc, argument: :doc_blob_id)
          end

          for name <- [:doc, :files, :fragile, :plain] do
            update :"update_#{name}_blob" do
              require_atomic? false
              argument :"#{name}_blob_id", :string, allow_nil?: true

              change attach_blob(name, argument: :"#{name}_blob_id")
            end
          end
        end
      end
    end
  end

  defp host_policies(policies) when policies in [:deny, :through_host] do
    quote do
      policies do
        policy always() do
          authorize_if actor_present()
        end
      end
    end
  end

  defp host_policies(_policies), do: nil
end
