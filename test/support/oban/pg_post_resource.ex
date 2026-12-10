defmodule AshStorage.Test.PgPostResource do
  @moduledoc false
  # The Postgres host the attach matrix runs through, on the table `posts`.
  #
  # Options:
  #
  #   * `:storage` - `{blob, attachment}`
  #   * `:domain` - default `AshStorage.Test.OpenDomain`
  #   * `:policies` - `nil`, or `:deny` for a host that requires an actor

  defmacro __using__(opts) do
    {blob, attachment} = Keyword.fetch!(opts, :storage)
    domain = Keyword.get(opts, :domain, AshStorage.Test.OpenDomain)
    deny? = Keyword.get(opts, :policies) == :deny

    policies =
      if deny? do
        quote do
          policies do
            policy always() do
              authorize_if actor_present()
            end
          end
        end
      end

    authorizers = if deny?, do: [Ash.Policy.Authorizer], else: []

    quote do
      use Ash.Resource,
        domain: unquote(domain),
        data_layer: AshPostgres.DataLayer,
        authorizers: unquote(authorizers),
        extensions: [AshStorage]

      postgres do
        table "posts"
        repo(AshStorage.TestRepo)
      end

      storage do
        # the test service, which refuses to upload the content "REFUSE"
        service({AshStorage.Test.RefusingUploadService, []})
        blob_resource(unquote(blob))
        attachment_resource(unquote(attachment))

        has_one_attached :cover_image do
          variant(:eager_upper, AshStorage.Test.UppercaseVariant, generate: :eager)
          variant(:oban_upper, AshStorage.Test.UppercaseVariant, generate: :oban)
        end

        has_many_attached(:documents, dependent: :detach)

        has_one_attached :report do
          analyzer(AshStorage.Test.TestAnalyzer, analyze: :oban)
          variant(:eager_upper, AshStorage.Test.UppercaseVariant, generate: :eager)
          variant(:oban_upper, AshStorage.Test.UppercaseVariant, generate: :oban)
        end

        # the first variant is made before the second fails
        has_one_attached :fragile do
          variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
          variant(:checked, AshStorage.Test.FailOnMarkerVariant, generate: :eager)
        end
      end

      unquote(policies)

      attributes do
        uuid_primary_key :id
        attribute :title, :string, allow_nil?: false, public?: true
      end

      actions do
        defaults [:read, :destroy, create: [:title], update: [:title]]

        for name <- [:cover_image, :report, :fragile] do
          update :"update_#{name}" do
            require_atomic? false
            argument name, :file, allow_nil?: true

            change attach_file(name)
          end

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
