defmodule AshStorage.Test.MultipartEtagService do
  @moduledoc false
  # Simulates an S3 multipart object: `head/2` reports no checksum, since a
  # multipart ETag is not the body's MD5. Confirmation then fails loud when
  # the blob declares a checksum and passes when it declares none.
  use AshStorage.Test.DelegatingService

  @impl true
  def head(_key, _ctx) do
    {:ok, %{byte_size: nil, checksum: nil, content_type: nil}}
  end
end
