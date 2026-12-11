defmodule AshStorage.Test.ChecksumVerifyingService do
  @moduledoc false
  # Mimics S3's verification in transit: rejects an upload whose body does
  # not match the SHA-256 the source carries, and stores nothing.
  use AshStorage.Test.DelegatingService

  @impl true
  def upload(key, source, ctx) do
    {:sha256, expected} = source.checksum

    case :sha256 |> :crypto.hash(AshStorage.Service.Source.binary(source)) |> Base.encode64() do
      ^expected ->
        AshStorage.Service.Test.upload(key, source, ctx)

      actual ->
        {:error,
         %AshStorage.Error.ChecksumMismatch{
           operation: :upload,
           key: key,
           algorithm: :sha256,
           expected: expected,
           actual: actual
         }}
    end
  end
end
