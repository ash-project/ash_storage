defmodule AshStorage.VariantGenerator do
  @moduledoc false

  alias AshStorage.Pipeline.{BlobKey, Scope, State, Target}
  alias AshStorage.Service.Context
  alias AshStorage.VariantDefinition

  @doc """
  Generate a variant blob from a source blob.

  Downloads the source, runs the transform, uploads the result, and creates a variant blob record.
  Returns `{:ok, variant_blob}` or `{:error, reason}`.
  """
  def generate(source_blob, variant_def, %Target{} = target, %Scope{} = scope) do
    {module, opts} = VariantDefinition.normalize(variant_def)
    digest = VariantDefinition.digest(variant_def)
    content_type = source_blob.content_type || "application/octet-stream"

    if module.accept?(content_type) do
      do_generate(source_blob, module, opts, digest, variant_def.name, target, scope)
    else
      {:error, :not_accepted}
    end
  end

  defp do_generate(source_blob, module, opts, digest, variant_name, target, scope) do
    case existing(source_blob, variant_name, digest, target, scope) do
      {:ok, nil} -> generate_new(source_blob, module, opts, digest, variant_name, target, scope)
      other -> other
    end
  end

  # The variant by the blob resource's `:unique_variant` identity, whatever
  # the caller may read: a row that exists would refuse the insert anyway
  defp existing(source_blob, variant_name, digest, target, scope) do
    require Ash.Query

    name = to_string(variant_name)
    source_id = BlobKey.value(source_blob)

    target.blob_resource
    |> Ash.Query.filter(
      variant_of_blob_id == ^source_id and variant_name == ^name and
        variant_digest == ^digest
    )
    |> Ash.Query.limit(1)
    |> Ash.read(Scope.to_opts(scope, action: :read_blobs, authorize?: false))
    |> case do
      {:ok, [variant]} -> {:ok, variant}
      {:ok, []} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  defp generate_new(source_blob, module, opts, digest, variant_name, target, scope) do
    with {:ok, {service_mod, ctx}} <- Target.service_context(target, scope),
         {:ok, source_data} <- AshStorage.Operations.download(source_blob, Scope.to_opts(scope)),
         {:ok, transform_result, variant_data} <- run_transform(module, opts, source_data) do
      upload_and_create_variant(
        source_blob,
        variant_name,
        digest,
        transform_result,
        variant_data,
        target,
        scope,
        service_mod,
        ctx
      )
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp run_transform(module, opts, source_data) do
    source_path =
      Path.join(System.tmp_dir!(), "ash_storage_variant_src_#{AshStorage.generate_key()}")

    dest_path =
      Path.join(System.tmp_dir!(), "ash_storage_variant_dst_#{AshStorage.generate_key()}")

    File.write!(source_path, source_data)

    try do
      case module.transform(source_path, dest_path, opts) do
        {:ok, metadata} ->
          variant_data = File.read!(dest_path)
          {:ok, metadata, variant_data}

        {:error, reason} ->
          {:error, reason}
      end
    after
      File.rm(source_path)
      File.rm(dest_path)
    end
  end

  # sobelow_skip ["Crypto.WeakHash"]
  defp upload_and_create_variant(
         source_blob,
         variant_name,
         digest,
         transform_metadata,
         variant_data,
         target,
         scope,
         service_mod,
         ctx
       ) do
    checksum = AshStorage.Checksum.compute(:md5, variant_data)
    byte_size = byte_size(variant_data)

    variant_content_type =
      Map.get(transform_metadata, :content_type, source_blob.content_type)

    variant_filename =
      Map.get(transform_metadata, :filename, "#{variant_name}_#{source_blob.filename}")

    # the rest of what the transform returned
    analysis =
      case Map.drop(transform_metadata, [:content_type, :filename]) do
        extra when extra == %{} -> %{}
        extra -> %{"transform" => State.stringify_keys(extra)}
      end

    # Mirrors what attach.ex and handle_file_argument.ex already do for the
    # primary upload: without this, ctx.content_type and ctx.filename are
    # nil for every variant, so services that forward them onto the
    # underlying object (e.g. AshStorage.Service.S3 setting the Content-Type
    # header) silently lose them for variants specifically.
    ctx =
      ctx
      |> Context.put_expected_md5(AshStorage.Checksum.md5(checksum))
      |> Context.put_blob_metadata(content_type: variant_content_type, filename: variant_filename)

    with {:ok, key} <- AshStorage.resolve_variant_key(source_blob.key),
         {:ok, extra_blob_attrs} <- normalize_upload(service_mod.upload(key, variant_data, ctx)) do
      blob_attrs =
        %{
          key: key,
          filename: variant_filename,
          content_type: variant_content_type,
          byte_size: byte_size,
          checksum: checksum,
          service_name: service_mod,
          service_opts: Target.persistable_service_opts(service_mod, ctx.service_opts),
          analysis: analysis,
          variant_of_blob_id: BlobKey.value(source_blob),
          variant_name: to_string(variant_name),
          variant_digest: digest
        }
        |> Map.merge(extra_blob_attrs)

      target.blob_resource
      |> AshStorage.Pipeline.Rows.create_variant(blob_attrs, Scope.to_opts(scope))
      |> keep_winner(source_blob, variant_name, digest, key, service_mod, ctx, target, scope)
    end
  end

  # Another call generated the same variant in the meantime, and the identity
  # refused this insert: the file just uploaded goes, and the other row is
  # the variant. This runs only when no transaction is open, which an attach
  # makes sure of for its eager variants; inside a transaction the caller
  # opened, Ash rolls it back and the action fails, leaving this upload
  # behind.
  defp keep_winner({:ok, _} = created, _, _, _, _, _, _, _, _), do: created

  defp keep_winner(
         {:error, _} = error,
         source_blob,
         variant_name,
         digest,
         key,
         service_mod,
         ctx,
         target,
         scope
       ) do
    case existing(source_blob, variant_name, digest, target, scope) do
      {:ok, %{} = winner} ->
        service_mod.delete(key, ctx)
        {:ok, winner}

      _ ->
        error
    end
  end

  defp normalize_upload(:ok), do: {:ok, %{}}
  defp normalize_upload({:ok, attrs}) when is_map(attrs), do: {:ok, attrs}
  defp normalize_upload({:error, _} = error), do: error
end
