defmodule AshStorage.Test.ServicePost do
  @moduledoc false
  # Defines a host resource over the test domain's shared blob and polymorphic
  # attachment resources, whose attachments use the `:service` given: a host
  # per test service.

  defmacro __using__(opts) do
    service = Keyword.fetch!(opts, :service)

    quote do
      use Ash.Resource,
        domain: AshStorage.Test.Domain,
        data_layer: Ash.DataLayer.Ets,
        extensions: [AshStorage]

      ets do
        private? true
      end

      storage do
        service({unquote(service), []})
        blob_resource(AshStorage.Test.Blob)
        attachment_resource(AshStorage.Test.PolymorphicAttachment)

        has_one_attached(:cover_image)

        has_one_attached :document do
          variant(:eager_uppercase, AshStorage.Test.UppercaseVariant, generate: :eager)
        end
      end

      attributes do
        uuid_primary_key :id
        attribute :title, :string, allow_nil?: false
      end

      actions do
        defaults [:read, :destroy, create: [:title], update: [:title]]

        create :create_with_image do
          accept [:title]
          argument :cover_image, :file, allow_nil?: true

          change attach_file(:cover_image)
        end

        update :update_cover_image do
          require_atomic? false
          argument :cover_image, :file, allow_nil?: true

          change attach_file(:cover_image)
        end

        update :attach_blob do
          require_atomic? false
          argument :cover_image_blob_id, :string, allow_nil?: true

          change attach_blob(:cover_image, argument: :cover_image_blob_id)
        end
      end
    end
  end
end

defmodule AshStorage.Test.NoHeadPost do
  @moduledoc false
  use AshStorage.Test.ServicePost, service: AshStorage.Test.NoHeadService
end

defmodule AshStorage.Test.MultipartEtagPost do
  @moduledoc false
  use AshStorage.Test.ServicePost, service: AshStorage.Test.MultipartEtagService
end

defmodule AshStorage.Test.ActorRequiredPost do
  @moduledoc false
  use AshStorage.Test.ServicePost, service: AshStorage.Test.ActorRequiredService
end

defmodule AshStorage.Test.ChecksumVerifyingPost do
  @moduledoc false
  use AshStorage.Test.ServicePost, service: AshStorage.Test.ChecksumVerifyingService
end

defmodule AshStorage.Test.ExtraAttrsPost do
  @moduledoc false
  use AshStorage.Test.ServicePost, service: AshStorage.Test.ExtraAttrsService
end
