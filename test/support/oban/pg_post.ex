defmodule AshStorage.Test.PgPost do
  @moduledoc false
  use AshStorage.Test.PgPostResource,
    domain: AshStorage.Test.PgDomain,
    storage: {AshStorage.Test.PgBlob, AshStorage.Test.PgAttachment}
end
