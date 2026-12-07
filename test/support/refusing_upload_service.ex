defmodule AshStorage.Test.RefusingUploadService do
  @moduledoc false
  # The test service, except that `upload/3` refuses the content "REFUSE"
  use AshStorage.Test.DelegatingService

  @impl true
  def upload(key, data, ctx) do
    if IO.iodata_to_binary(data) == "REFUSE",
      do: {:error, :upload_refused},
      else: AshStorage.Service.Test.upload(key, data, ctx)
  end
end
