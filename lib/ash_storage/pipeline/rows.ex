defmodule AshStorage.Pipeline.Rows do
  @moduledoc false
  # The one place that writes the attributes of blob and attachment rows.
  # Those attributes are not writable, and the generated actions accept
  # nothing, so no action of the user's and no API layer can set them; the
  # library sets them on the changeset with `force_change_attributes/2` and
  # runs the generated action.
  #
  # `opts` are the options of `Scope.to_opts/2`.

  @changeset_opts [:actor, :tenant, :authorize?, :tracer, :context]

  # What a new blob row may be given besides its `state`. A service's extra
  # attributes from `upload/3`, written when the upload is done, are held to
  # the same list; the state is the library's alone and is added after the
  # check, so a service cannot, say, mark a new blob for purge.
  @blob_attributes [
    :key,
    :filename,
    :content_type,
    :byte_size,
    :checksum,
    :service_name,
    :service_opts,
    :metadata
  ]

  # A variant's row takes the same, names its source, and keeps what its
  # transform returned
  @variant_attributes @blob_attributes ++
                        [
                          :variant_of_blob_id,
                          :variant_name,
                          :variant_digest,
                          :variant_status,
                          :analysis
                        ]

  # What an update of a blob may change. The rest is set when the row is
  # created and stays.
  @updatable [
    :metadata,
    :analysis,
    :ash_storage,
    :pending_analyzers,
    :pending_variants,
    :state,
    :variant_status,
    :checksum
  ]

  @doc """
  Creates a blob row in `state` with `attrs`, the attributes of the file it
  stands for.
  """
  @spec create_blob(Ash.Resource.t(), map(), :pending | :stored, keyword()) ::
          {:ok, struct()} | {:error, term()}
  def create_blob(blob_resource, attrs, state, opts) when state in [:pending, :stored] do
    with :ok <- check_new_blob(attrs, @blob_attributes, attrs[:service_name]),
         {:ok, attrs} <- normalize_checksum(attrs) do
      case create(blob_resource, :create_blob, Map.put(attrs, :state, state), opts) do
        {:error, error} -> {:error, key_taken(error, attrs[:key])}
        created -> created
      end
    end
  end

  @doc """
  Moves a `:pending` blob to `:stored` once its file is in the service,
  with the extra attributes the service returned from `upload/3`. They are
  held to what a new blob takes, since the row was created without them.
  """
  @spec store_blob(struct(), map(), keyword()) :: {:ok, struct()} | {:error, term()}
  def store_blob(blob, extra, opts) do
    with :ok <- check_new_blob(extra, @blob_attributes, blob.service_name),
         {:ok, extra} <- normalize_checksum(extra) do
      blob
      |> Ash.Changeset.for_update(:update_blob, %{}, Keyword.take(opts, @changeset_opts))
      |> Ash.Changeset.force_change_attributes(Map.put(extra, :state, :stored))
      |> Ash.update(opts)
      |> case do
        {:error, error} -> {:error, key_taken(error, Map.get(extra, :key, blob.key))}
        stored -> stored
      end
    end
  end

  @doc """
  Stamps `updated_at` on `blob`, so that its age counts from now.
  """
  @spec touch_blob(struct(), keyword()) :: {:ok, struct()} | {:error, term()}
  def touch_blob(blob, opts) do
    blob
    |> Ash.Changeset.for_update(:update_blob, %{}, Keyword.take(opts, @changeset_opts))
    |> Ash.Changeset.force_change_attribute(:updated_at, DateTime.utc_now())
    |> Ash.update(opts)
  end

  @doc """
  Destroys a blob row whose file never reached the service: the `:pending`
  row of a direct upload the service refused to sign.
  """
  @spec destroy_pending(struct(), keyword()) :: :ok | {:error, term()}
  def destroy_pending(blob, opts) do
    Ash.destroy(blob, Keyword.put(opts, :action, :destroy_blob))
  end

  # An identity on `key` refused the row: the key is another file's. It is
  # the error a fixed key gets before its upload, or after it when the key is
  # another service's and the blob resource declares an identity on `key`
  # alone. It is told apart by its field, `key`, whether the index refused the
  # row (`InvalidAttribute`) or Ash's check before the insert
  # (`InvalidChanges`); that covers the library's `:unique_key` identity,
  # which names `key` as its field, and an identity on `key` the resource
  # declares itself. This sees the error only when no transaction is open:
  # inside one, Ash rolls the transaction back and the action fails with the
  # identity's error as it is.
  defp key_taken(error, key) do
    taken? =
      error
      |> Ash.Error.to_error_class()
      |> Map.get(:errors, [])
      |> Enum.any?(&key_error?/1)

    if taken?, do: {:invalid_storage_key, :taken, key}, else: error
  end

  # a unique index on `key`, not a missing or invalid value
  defp key_error?(%Ash.Error.Changes.InvalidAttribute{field: :key, private_vars: vars})
       when is_list(vars),
       do: vars[:constraint_type] == :unique

  defp key_error?(%Ash.Error.Changes.InvalidChanges{fields: [:key]}), do: true
  defp key_error?(_error), do: false

  @doc "Creates the blob row of a variant, which is stored and ready when it is created."
  @spec create_variant(Ash.Resource.t(), map(), keyword()) :: {:ok, struct()} | {:error, term()}
  def create_variant(blob_resource, attrs, opts) do
    with :ok <- check_new_blob(attrs, @variant_attributes, attrs[:service_name]),
         {:ok, attrs} <- normalize_checksum(attrs) do
      create(
        blob_resource,
        :create_variant,
        Map.merge(attrs, %{state: :stored, variant_status: :ready}),
        opts
      )
    end
  end

  defp check_new_blob(attrs, allowed, service_mod) do
    case Map.keys(attrs) -- allowed do
      [] ->
        :ok

      other ->
        {:error,
         "#{inspect(service_mod)} returned attributes from upload/3 that a new " <>
           "blob does not take: #{Enum.map_join(other, ", ", &inspect/1)}. It may return " <>
           Enum.map_join(allowed, ", ", &inspect/1) <> "."}
    end
  end

  @doc "Creates an attachment row that links a blob to its owner."
  @spec create_attachment(Ash.Resource.t(), map(), keyword()) ::
          {:ok, struct()} | {:error, term()}
  def create_attachment(attachment_resource, attrs, opts) do
    create(attachment_resource, :create_attachment, attrs, opts)
  end

  @doc """
  Updates `blob` through `action` with `attrs`, which may only name the
  attributes the library changes after a blob is created.
  """
  @spec update_blob(struct(), atom(), map(), keyword()) :: {:ok, struct()} | {:error, term()}
  def update_blob(blob, action, attrs, opts) do
    case Map.keys(attrs) -- @updatable do
      [] ->
        with {:ok, attrs} <- normalize_checksum(attrs) do
          blob
          |> Ash.Changeset.for_update(action, %{}, Keyword.take(opts, @changeset_opts))
          |> Ash.Changeset.force_change_attributes(attrs)
          |> Ash.update(opts)
        end

      other ->
        raise ArgumentError,
              "a blob's #{Enum.map_join(other, ", ", &inspect/1)} is set when it is created " <>
                "and not updated"
    end
  end

  # Every checksum is stored tagged with its algorithm (`AshStorage.Checksum`):
  # the one the library computes, one a client declares for a direct upload,
  # and one a service returns from `upload/3`. A bare value is an MD5, as
  # before the tag; `""` is none. One that cannot be read is refused.
  defp normalize_checksum(%{checksum: checksum} = attrs) do
    with {:ok, stored} <- AshStorage.Checksum.normalize(checksum) do
      {:ok, %{attrs | checksum: stored}}
    end
  end

  defp normalize_checksum(attrs), do: {:ok, attrs}

  defp create(resource, action, attrs, opts) do
    resource
    |> Ash.Changeset.for_create(action, %{}, Keyword.take(opts, @changeset_opts))
    |> Ash.Changeset.force_change_attributes(attrs)
    |> Ash.create(opts)
  end
end
