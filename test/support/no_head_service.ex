defmodule AshStorage.Test.NoHeadService do
  @moduledoc false
  # Delegates to `AshStorage.Service.Test` but deliberately has no `head/2`,
  # to exercise the AttachBlob path that warns and links without verification.
  use AshStorage.Test.DelegatingService, head: false
end
