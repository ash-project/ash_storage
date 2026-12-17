defmodule AshStorage.Test.WrappingService do
  @moduledoc false
  # A service that stores through the service its `:inner` option names and
  # keeps a secret for each file in the blob's state, as a service that
  # encrypts would. What it stores is an 8-byte header and the bytes XORed
  # with a 16-byte pad drawn for the file. This hides nothing: it gives the
  # tests stored bytes that differ from the file's and a state without which
  # the file cannot be read, and is not a way to protect data.
  #
  # The pad is kept XORed with one of the keys of the `:keys` option, and
  # the key's id beside it, so that a key can be retired by rewriting the
  # state:
  #
  #     %{"key_id" => "k1", "pad" => base64, "inner" => inner_state}
  #
  # Options:
  #
  #   * `:inner` - (required) the name of the service it stores through
  #   * `:keys` - `%{id => 16-byte binary}`, default one key, "k1"
  #   * `:current` - the id of the key new files use, default "k1"
  #   * `:checksum?` - whether it grants `:logical_checksum`, default true
  #
  # It grants `:range` when the inner service does, and neither `:url` nor
  # `:direct_upload`: the inner service holds the stored bytes, not the
  # file's.
  use AshStorage.Service

  alias AshStorage.Error
  alias AshStorage.Service.{Context, Source}
  alias AshStorage.Services

  @header "WRAPPED!"
  @header_size byte_size(@header)
  @pad_size 16
  @default_keys %{"k1" => "0123456789abcdef"}

  @doc "The bytes it stores before the file's."
  def header, do: @header

  @impl true
  def capabilities(ctx) do
    case inner(ctx) do
      {:ok, {inner, inner_ctx}} ->
        range = if :range in inner.capabilities(inner_ctx), do: [:range], else: []
        checksum = if Keyword.get(ctx.service_opts, :checksum?, true), do: [:logical_checksum]
        List.wrap(checksum) ++ range

      {:error, _} ->
        []
    end
  end

  @impl true
  def upload(key, %Source{} = source, ctx) do
    data = Source.binary(source)
    pad = :crypto.strong_rand_bytes(@pad_size)

    with :ok <- verify(key, ctx, source, data),
         {:ok, kept} <- keep(pad, Keyword.get(ctx.service_opts, :current, "k1"), ctx, key),
         {:ok, {inner, inner_ctx}} <- inner(ctx),
         {:ok, result} <- inner.upload(key, Source.new(@header <> mask(data, pad, 0)), inner_ctx) do
      case result do
        %{state: inner_state} when inner_state != nil ->
          {:ok, %{state: Map.put(kept, "inner", inner_state)}}

        _ ->
          {:ok, %{state: kept}}
      end
    end
  end

  # The inner service is asked first, so that a missing file is NotFound
  # with or without a state
  @impl true
  def stream(key, ctx, opts) do
    {first, _last} = opts[:range] || {0, nil}

    with {:ok, {inner, inner_ctx}} <- inner(ctx),
         {:ok, chunks} <- inner_stream(inner, key, inner_ctx, opts[:range]),
         {:ok, pad} <- pad(key, ctx) do
      {:ok,
       Stream.transform(chunks, first, fn chunk, offset ->
         {[mask(chunk, pad, offset)], offset + byte_size(chunk)}
       end)}
    end
  end

  # The stored bytes after the header, or the range of them that holds the
  # file's range
  defp inner_stream(inner, key, inner_ctx, nil) do
    if :range in inner.capabilities(inner_ctx) do
      inner.stream(key, inner_ctx, range: {@header_size, nil})
    else
      with {:ok, chunks} <- inner.stream(key, inner_ctx, []), do: {:ok, drop_header(chunks)}
    end
  end

  defp inner_stream(inner, key, inner_ctx, {first, last}),
    do: inner.stream(key, inner_ctx, range: {first + @header_size, last && last + @header_size})

  defp drop_header(chunks) do
    Stream.transform(chunks, @header_size, fn chunk, left ->
      drop = min(left, byte_size(chunk))
      {[binary_part(chunk, drop, byte_size(chunk) - drop)], left - drop}
    end)
  end

  # The inner checksum is of the stored bytes, so none is reported
  @impl true
  def head(key, ctx) do
    with {:ok, {inner, inner_ctx}} <- inner(ctx),
         {:ok, head} <- inner.head(key, inner_ctx) do
      {:ok,
       %{
         byte_size: head.byte_size && head.byte_size - @header_size,
         checksum: nil,
         content_type: nil
       }}
    end
  end

  @impl true
  def delete(key, ctx) do
    with {:ok, {inner, inner_ctx}} <- inner(ctx), do: inner.delete(key, inner_ctx)
  end

  defp verify(key, ctx, source, data) do
    {:sha256, expected} = Source.checksum(source, :sha256)
    actual = :sha256 |> :crypto.hash(data) |> Base.encode64()

    if expected == actual,
      do: :ok,
      else:
        {:error,
         %Error.ChecksumMismatch{
           service: ctx.service,
           operation: :upload,
           key: key,
           algorithm: :sha256,
           expected: expected,
           actual: actual
         }}
  end

  @doc "`state` with the file's pad kept under the key `to` of `keys` instead."
  def rekey(%{"key_id" => from, "pad" => kept} = state, keys, to) do
    pad = :crypto.exor(Base.decode64!(kept), Map.fetch!(keys, from))
    %{state | "key_id" => to, "pad" => Base.encode64(:crypto.exor(pad, Map.fetch!(keys, to)))}
  end

  # The pad of the file, from its state; without the state, or its key, the
  # file cannot be read
  defp pad(key, ctx) do
    with %{"key_id" => id, "pad" => kept} <- ctx.state || %{},
         {:ok, secret} <- secret(ctx, id),
         {:ok, kept} <- Base.decode64(kept) do
      {:ok, :crypto.exor(kept, secret)}
    else
      _ ->
        {:error,
         %Error.Invalid{service: ctx.service, operation: :stream, key: key, reason: :no_key}}
    end
  end

  defp keep(pad, id, ctx, key) do
    case secret(ctx, id) do
      {:ok, secret} ->
        {:ok, %{"key_id" => id, "pad" => Base.encode64(:crypto.exor(pad, secret))}}

      :error ->
        {:error,
         %Error.Invalid{service: ctx.service, operation: :upload, key: key, reason: :no_key}}
    end
  end

  defp secret(%Context{service_opts: opts}, id),
    do: opts |> Keyword.get(:keys, @default_keys) |> Map.fetch(id)

  # The bytes XORed with the pad repeated from `offset` on
  defp mask(data, pad, offset) do
    size = byte_size(data)
    shift = rem(offset, @pad_size)
    pads = :binary.copy(pad, div(size + shift, @pad_size) + 1)
    :crypto.exor(data, binary_part(pads, shift, size))
  end

  # The service :inner names, with its entry of this service's state
  defp inner(ctx) do
    with {:ok, {module, inner_ctx}} <-
           Services.child(ctx, Keyword.fetch!(ctx.service_opts, :inner)) do
      {:ok, {module, %{inner_ctx | state: Map.get(ctx.state || %{}, "inner")}}}
    end
  end
end
