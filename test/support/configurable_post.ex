defmodule AshStorage.Test.ConfigurablePost do
  @moduledoc false
  use Ash.Resource,
    domain: AshStorage.Test.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshStorage]

  ets do
    private? true
  end

  storage do
    # tests redefine `:configurable` and `:mirrored_documents` in the blob
    # resource's configuration
    service(:configurable)
    blob_resource(AshStorage.Test.Blob)
    attachment_resource(AshStorage.Test.PolymorphicAttachment)

    has_one_attached(:avatar)
    has_one_attached(:mirrored_avatar, service: :mirrored)
    has_one_attached(:legacy_mirror_avatar, service: :legacy_mirror)
    has_many_attached(:mirrored_documents, service: :mirrored_documents)
  end

  attributes do
    uuid_primary_key :id
    attribute :title, :string, allow_nil?: false
  end

  actions do
    defaults [:read, :destroy, create: [:title], update: [:title]]

    update :attach_avatar_blob do
      require_atomic? false
      argument :avatar_blob_id, :string, allow_nil?: true

      change attach_blob(:avatar, argument: :avatar_blob_id)
    end

    update :update_avatar_file do
      require_atomic? false
      argument :avatar_file, Ash.Type.File, allow_nil?: true

      change attach_file(:avatar, argument: :avatar_file)
    end
  end
end
