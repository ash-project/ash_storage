defmodule AshStorage.Test.OpenDomain do
  @moduledoc false
  # The domain of resources defined in test files
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    allow_unregistered? true
  end
end
