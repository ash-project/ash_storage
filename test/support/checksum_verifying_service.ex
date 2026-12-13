defmodule AshStorage.Test.ChecksumVerifyingService do
  @moduledoc false
  # Mimics S3/Azure server-side `Content-MD5` verification: rejects an upload
  # whose body does not match the context's `:expected_md5`.
  use AshStorage.Test.DelegatingService

  @impl true
  def upload(key, source, ctx) do
    case verify(ctx.expected_md5, AshStorage.Service.Source.binary(source)) do
      :ok -> AshStorage.Service.Test.upload(key, source, ctx)
      {:error, error} -> {:error, %{error | key: key}}
    end
  end

  defp verify(nil, _data),
    do: {:error, %AshStorage.Error.Invalid{operation: :upload, reason: :missing_expected_md5}}

  defp verify(expected, data) do
    case data |> IO.iodata_to_binary() |> :erlang.md5() |> Base.encode64() do
      ^expected ->
        :ok

      actual ->
        {:error,
         %AshStorage.Error.ChecksumMismatch{
           operation: :upload,
           algorithm: :md5,
           expected: expected,
           actual: actual
         }}
    end
  end
end
