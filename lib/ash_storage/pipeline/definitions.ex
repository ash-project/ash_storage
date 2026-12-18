defmodule AshStorage.Pipeline.Definitions do
  @moduledoc false
  # Which attachment declarations apply to a blob now: those of the
  # attachments whose rows reference it. A job resolves the analyzers it runs
  # here, from the code that is loaded, rather than from what the attach
  # recorded, so that a definition that changed or went away since is seen
  # as it is. No stored text becomes an atom: attachment names are compared
  # as text against the declared ones.

  require Ash.Query

  alias AshStorage.Pipeline.{BlobKey, Scope}

  @type declaration :: {Ash.Resource.t(), AshStorage.AttachmentDefinition.t()}

  @doc """
  The `{host, attachment}` declarations whose attachment rows reference
  `blob`, read as one of the library's calls in the scope's tenant.
  """
  @spec for_blob(struct(), Scope.t()) :: {:ok, [declaration()]} | {:error, term()}
  def for_blob(blob, %Scope{} = scope) do
    blob.__struct__
    |> AshStorage.BlobResource.Info.attachment_resources()
    |> Enum.reduce_while({:ok, []}, fn attachment_resource, {:ok, found} ->
      case declared_in(attachment_resource, blob, scope) do
        {:ok, more} -> {:cont, {:ok, found ++ more}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @doc """
  The `{host, attachment}` declaration that `host_name`, a host resource as
  `inspect/1` writes its module name, and `attachment_name` name among the
  hosts of `blob_resource`'s attachment resources, or `:error`. Compared as
  text, so that no atom is made from either; nothing is read.
  """
  @spec declared(Ash.Resource.t(), String.t(), String.t()) :: {:ok, declaration()} | :error
  def declared(blob_resource, host_name, attachment_name)
      when is_binary(host_name) and is_binary(attachment_name) do
    blob_resource
    |> AshStorage.BlobResource.Info.attachment_resources()
    |> Enum.flat_map(&candidates/1)
    |> Enum.find_value(:error, fn {host, attachment, _owner} ->
      if inspect(host) == host_name and to_string(attachment.name) == attachment_name,
        do: {:ok, {host, attachment}}
    end)
  end

  @doc """
  `:ok` when each host that an attachment resource of `blob_resource` lists
  can be loaded and is a storage host of that attachment resource; else an
  error that names the first one that is not. Elsewhere such a host counts
  as declaring nothing, which is safe for what is generated and not for
  what is removed.
  """
  @spec check_hosts(Ash.Resource.t()) :: :ok | {:error, AshStorage.Error.Invalid.t()}
  def check_hosts(blob_resource) do
    blob_resource
    |> AshStorage.BlobResource.Info.attachment_resources()
    |> Enum.flat_map(fn attachment_resource ->
      for {host, _owner} <- owners(attachment_resource), do: {host, attachment_resource}
    end)
    |> Enum.find_value(:ok, fn {host, attachment_resource} ->
      cond do
        not Code.ensure_loaded?(host) ->
          host_error(
            :host_not_loaded,
            "the host #{inspect(host)}, listed by #{inspect(attachment_resource)}, cannot be loaded"
          )

        not storage_host?(host, attachment_resource) ->
          host_error(
            :not_a_storage_host,
            "the host #{inspect(host)}, listed by #{inspect(attachment_resource)}, is not a " <>
              "storage host whose attachment resource is #{inspect(attachment_resource)}"
          )

        true ->
          nil
      end
    end)
  end

  defp host_error(reason, detail),
    do: {:error, %AshStorage.Error.Invalid{operation: :prune_variants, reason: {reason, detail}}}

  # Asks, for each attachment that a host of `attachment_resource` declares,
  # whether a row of that host and name references the blob: one read per
  # declaration, by `blob_id`, limited to one row. It never reads every row
  # of a blob that many records share; its cost is bounded by the number of
  # declarations, not by the number of rows.
  defp declared_in(attachment_resource, blob, scope) do
    blob_id = BlobKey.value(blob)

    attachment_resource
    |> candidates()
    |> Enum.reduce_while({:ok, []}, fn {host, attachment, owner}, {:ok, found} ->
      attachment_resource
      |> Ash.Query.filter(blob_id == ^blob_id and name == ^to_string(attachment.name))
      |> owned_by(owner)
      |> Ash.Query.limit(1)
      |> Ash.read(Scope.to_opts(scope, action: :read_attachments, authorize?: false))
      |> case do
        {:ok, []} -> {:cont, {:ok, found}}
        {:ok, [_]} -> {:cont, {:ok, found ++ [{host, attachment}]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp owned_by(query, {:record_type, record_type}),
    do: Ash.Query.filter(query, record_type == ^record_type)

  defp owned_by(query, {:foreign_key, foreign_key}),
    do: Ash.Query.filter(query, not is_nil(^Ash.Expr.ref(foreign_key)))

  # The attachments that use the attachment resource, of each host it lists
  # with `host` or `belongs_to_resource`, and how a row points at that host
  defp candidates(attachment_resource) do
    for {host, owner} <- owners(attachment_resource),
        storage_host?(host, attachment_resource),
        attachment <- AshStorage.Info.attachments(host) do
      {host, attachment, owner}
    end
  end

  # Each host the attachment resource lists, and how a row points at it
  # sobelow_skip ["DOS.BinToAtom"]
  defp owners(attachment_resource) do
    Enum.map(AshStorage.AttachmentResource.Info.hosts(attachment_resource), fn host ->
      {host.resource, {:record_type, host.record_type}}
    end) ++
      Enum.map(AshStorage.AttachmentResource.Info.parents(attachment_resource), fn parent ->
        {parent.resource, {:foreign_key, :"#{parent.name}_id"}}
      end)
  end

  defp storage_host?(host, attachment_resource) do
    Code.ensure_loaded?(host) and AshStorage in Spark.extensions(host) and
      AshStorage.Info.storage_attachment_resource(host) == {:ok, attachment_resource}
  end
end
