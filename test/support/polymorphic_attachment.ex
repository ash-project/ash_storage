defmodule AshStorage.Test.PolymorphicAttachment do
  @moduledoc false
  use Ash.Resource,
    domain: AshStorage.Test.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshStorage.AttachmentResource]

  ets do
    private? true
  end

  attachment do
    blob_resource(AshStorage.Test.Blob)
    host "matrix_post", AshStorage.Test.Matrix.Plain.Post
    host "configurable_post", AshStorage.Test.ConfigurablePost
    host "key_rules_post", AshStorage.Test.KeyRulesPost
    host "no_head_post", AshStorage.Test.NoHeadPost
    host "multipart_etag_post", AshStorage.Test.MultipartEtagPost
    host "actor_required_post", AshStorage.Test.ActorRequiredPost
    host "checksum_verifying_post", AshStorage.Test.ChecksumVerifyingPost
    host "extra_attrs_post", AshStorage.Test.ExtraAttrsPost
  end

  attributes do
    uuid_primary_key :id
  end
end
