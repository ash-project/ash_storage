defmodule AshStorage.Pipeline.BlobUrl do
  @moduledoc false
  # The URL of a blob: the service's, or one that `AshStorage.Plug.Blobs`
  # serves, `<base_url>/<token>/<filename>`, where the token is a
  # `serve_blob` token signed with the blob resource's `signing_secret`.

  alias AshStorage.BlobResource.Info, as: BlobInfo
  alias AshStorage.Pipeline.{BlobKey, Scope}
  alias AshStorage.Services
  alias AshStorage.Token

  @serve_through [nil, :service, :app]
  @dispositions [nil, :inline, :attachment]

  @doc """
  The URL of `blob` as `opts` ask for it: `:serve_through`, `:disposition`
  and `:expires_in`, as `AshStorage.Operations.blob_url/2` describes them.
  Raises `ArgumentError` on an option of the wrong form.
  """
  @spec url(struct(), Scope.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def url(blob, %Scope{} = scope, opts) do
    serve_through = option!(opts, :serve_through, @serve_through)
    disposition = option!(opts, :disposition, @dispositions)
    expires_in = expires_in!(Keyword.get(opts, :expires_in))

    case serve_through do
      :app ->
        app_url(blob, scope, disposition, expires_in)

      :service ->
        with {:ok, service} <- AshStorage.Pipeline.Service.for_blob(blob, scope) do
          service_url(blob, service, disposition)
        end

      nil ->
        with {:ok, {module, ctx} = service} <- AshStorage.Pipeline.Service.for_blob(blob, scope) do
          if AshStorage.Pipeline.Service.granted?(module, ctx, :url),
            do: service_url(blob, service, disposition),
            else: app_url(blob, scope, disposition, expires_in)
        end
    end
  end

  defp option!(opts, name, allowed) do
    value = Keyword.get(opts, name)

    if value in allowed do
      value
    else
      raise ArgumentError,
            "invalid #{inspect(name)} option #{inspect(value)}. Expected one of: " <>
              Enum.map_join(Enum.reject(allowed, &is_nil/1), ", ", &inspect/1)
    end
  end

  defp expires_in!(nil), do: nil
  defp expires_in!(seconds) when is_integer(seconds) and seconds > 0, do: seconds

  defp expires_in!(other) do
    raise ArgumentError,
          "invalid :expires_in option #{inspect(other)}. Expected a positive integer"
  end

  # A disposition needs the service's `:url_disposition`, as for
  # `AshStorage.Plug.Redirect`; the lifetime is the service's.
  defp service_url(blob, {module, ctx}, disposition) do
    ctx = %{ctx | content_type: blob.content_type, filename: blob.filename}

    options = %AshStorage.Service.UrlOptions{
      disposition: disposition,
      filename: blob.filename,
      content_type: blob.content_type
    }

    with :ok <- disposition_granted(module, ctx, disposition) do
      AshStorage.Pipeline.Service.url(module, blob.key, ctx, options)
    end
  end

  defp disposition_granted(_module, _ctx, nil), do: :ok

  defp disposition_granted(module, ctx, _disposition),
    do: AshStorage.Pipeline.Service.check_grant(module, ctx, :url_disposition, :url)

  defp app_url(%blob_resource{} = blob, scope, disposition, expires_in) do
    with {:ok, base_url} <- base_url(blob),
         {:ok, secret} <- secret(blob) do
      tenant = scope.tenant || Services.blob_tenant(blob_resource, blob)

      claims = %{
        "b" => to_string(BlobKey.value(blob)),
        "m" => inspect(blob_resource),
        "n" => tenant_claim(tenant, blob_resource),
        "d" => disposition && Atom.to_string(disposition)
      }

      expires_in = expires_in || BlobInfo.seconds(BlobInfo.app_url_lifetime(blob_resource))
      token = Token.sign(claims, secret, purpose: :serve_blob, expires_in: expires_in)
      {:ok, base_url <> "/" <> token <> "/" <> name(blob.filename)}
    end
  end

  # The filename is for people and logs; the plug does not read it. A name
  # of `.` or `..` would be read as a path segment and move the URL up.
  defp name(filename) when filename in [".", ".."], do: "_"
  defp name(filename), do: URI.encode(filename, &URI.char_unreserved?/1)

  defp base_url(%blob_resource{} = blob) do
    case BlobInfo.base_url(blob_resource) do
      nil ->
        invalid(blob, :missing_base_url)

      value ->
        case AshStorage.BlobResource.validate_base_url(value) do
          {:ok, base_url} -> {:ok, base_url}
          {:error, _} -> invalid(blob, :invalid_base_url)
        end
    end
  end

  defp secret(%blob_resource{} = blob) do
    case BlobInfo.signing_secret(blob_resource) do
      nil -> invalid(blob, :missing_signing_secret)
      secret -> {:ok, secret}
    end
  end

  defp invalid(blob, reason),
    do: {:error, %AshStorage.Error.Invalid{operation: :blob_url, key: blob.key, reason: reason}}

  defp tenant_claim(nil, _blob_resource), do: nil

  defp tenant_claim(tenant, blob_resource),
    do: tenant |> Scope.to_tenant(blob_resource) |> to_string()
end
