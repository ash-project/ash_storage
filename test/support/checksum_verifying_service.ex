defmodule AshStorage.Test.ChecksumVerifyingService do
  @moduledoc false
  # Mimics S3/Azure server-side `Content-MD5` verification: rejects an upload
  # whose body does not match the context's `:expected_md5`.
  use AshStorage.Test.DelegatingService

  @impl true
  def upload(key, data, ctx) do
    case verify(ctx.expected_md5, data) do
      :ok -> AshStorage.Service.Test.upload(key, data, ctx)
      {:error, _} = error -> error
    end
  end

  defp verify(nil, _data), do: {:error, :missing_expected_md5}

  defp verify(expected, data) do
    actual = data |> IO.iodata_to_binary() |> :erlang.md5() |> Base.encode64()
    if actual == expected, do: :ok, else: {:error, :checksum_mismatch}
  end
end
