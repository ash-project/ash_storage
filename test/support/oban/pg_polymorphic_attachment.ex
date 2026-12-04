defmodule AshStorage.Test.PgPolymorphicAttachment do
  @moduledoc false
  # A polymorphic attachment resource on Postgres, over `PgBlob`, with a table
  # of its own: its rows name their host by record type and id, so its
  # identity is on those columns
  use Ash.Resource,
    domain: AshStorage.Test.PgDomain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage.AttachmentResource]

  postgres do
    table "storage_polymorphic_attachments"
    repo(AshStorage.TestRepo)
  end

  attachment do
    blob_resource(AshStorage.Test.PgBlob)
    host "pg_polymorphic_post", AshStorage.Test.PgPolymorphicPost
  end

  attributes do
    uuid_primary_key :id
  end
end

defmodule AshStorage.Test.PgPolymorphicPost do
  @moduledoc false
  # The Postgres host over `PgPolymorphicAttachment`, on the table `posts`
  use AshStorage.Test.PgPostResource,
    storage: {AshStorage.Test.PgBlob, AshStorage.Test.PgPolymorphicAttachment}
end
