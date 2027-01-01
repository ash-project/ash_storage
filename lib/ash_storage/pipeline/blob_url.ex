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

  @doc """
  The URL of `blob` for an attachment's URL calculations, as the
  attachment's `serve_through` says: `:app` gives the application URL;
  `:service` gives the service's URL when the service grants `:url`, else
  the application URL when the blob resource has a `base_url`, else the
  error of the service's `url/3`. The URL carries no disposition, and an
  application URL lives the blob resource's `app_url_lifetime`.
  """
  @spec for_attachment(struct(), Scope.t(), AshStorage.Pipeline.Target.t()) ::
          {:ok, String.t()} | {:error, term()}
  def for_attachment(blob, %Scope{} = scope, %AshStorage.Pipeline.Target{} = target) do
    case destination(blob, scope, target) do
      {:ok, :app} -> app_url(blob, scope, nil, nil)
      {:ok, {:service, service}} -> service_url(blob, service, nil)
      {:error, _} = error -> error
    end
  end

  @doc """
  Where the URLs of an attachment's `blob` point, by the rule of
  `for_attachment/3`: `{:ok, :app}`, without resolving the service under
  `serve_through :app`, or `{:ok, {:service, {module, ctx}}}`, also for a
  service that does not grant `:url` where no `base_url` stands in.
  """
  @spec destination(struct(), Scope.t(), AshStorage.Pipeline.Target.t()) ::
          {:ok, :app | {:service, {module(), AshStorage.Service.Context.t()}}} | {:error, term()}
  def destination(blob, %Scope{} = scope, %AshStorage.Pipeline.Target{} = target) do
    case AshStorage.Info.serve_through(target.resource, target.attachment) do
      :app ->
        {:ok, :app}

      :service ->
        with {:ok, {module, ctx} = service} <-
               AshStorage.Pipeline.Service.for_blob(blob, scope, target) do
          if AshStorage.Pipeline.Service.granted?(module, ctx, :url) or
               is_nil(BlobInfo.base_url(blob.__struct__)),
             do: {:ok, {:service, service}},
             else: {:ok, :app}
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

  # A disposition needs the service's `:url_disposition`, as for a
  # redirect of `AshStorage.Plug.Blobs`; the lifetime is the service's.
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

  @doc """
  The service's URL that `AshStorage.Plug.Blobs` redirects `blob` to, with
  `options` as the plug decided them. The service must grant `:url`, and
  `:url_disposition` for a forced download; an inline disposition is passed
  to a service without it, which serves the file as it does by default.
  """
  @spec redirect_url(struct(), {module(), AshStorage.Service.Context.t()}, struct()) ::
          {:ok, String.t()} | {:error, term()}
  def redirect_url(blob, {module, ctx}, %AshStorage.Service.UrlOptions{} = options) do
    ctx = %{ctx | content_type: blob.content_type, filename: blob.filename}
    forced = if options.disposition == :attachment, do: :attachment

    with :ok <- AshStorage.Pipeline.Service.check_grant(module, ctx, :url, :url),
         :ok <- disposition_granted(module, ctx, forced) do
      AshStorage.Pipeline.Service.url(module, blob.key, ctx, options)
    end
  end

  defp disposition_granted(_module, _ctx, nil), do: :ok

  defp disposition_granted(module, ctx, _disposition),
    do: AshStorage.Pipeline.Service.check_grant(module, ctx, :url_disposition, :url)

  @doc """
  The URL of the variant route for `variant_def` of `source`, an attachment's
  blob of `target`: `<base_url>/<token>/<variant>`, where the token names
  the source blob, its tenant, the host, the attachment and the variant,
  and lives the blob resource's `app_url_lifetime`. Reads nothing.
  """
  @spec variant_url(struct(), Scope.t(), AshStorage.Pipeline.Target.t(), struct()) ::
          {:ok, String.t()} | {:error, term()}
  def variant_url(source, %Scope{} = scope, target, variant_def) do
    variant = %{
      "r" => inspect(target.resource),
      "a" => to_string(target.attachment.name),
      "v" => to_string(variant_def.name)
    }

    sign(source, scope, variant, nil, to_string(variant_def.name))
  end

  defp app_url(blob, scope, disposition, expires_in) do
    claims = %{"d" => disposition && Atom.to_string(disposition)}
    sign(blob, scope, claims, expires_in, blob.filename)
  end

  defp sign(%blob_resource{} = blob, scope, claims, expires_in, filename) do
    with {:ok, base_url} <- base_url(blob),
         {:ok, secret} <- secret(blob) do
      tenant = scope.tenant || Services.blob_tenant(blob_resource, blob)

      claims =
        Map.merge(claims, %{
          "b" => to_string(BlobKey.value(blob)),
          "m" => inspect(blob_resource),
          "n" => tenant_claim(tenant, blob_resource)
        })

      expires_in = expires_in || BlobInfo.seconds(BlobInfo.app_url_lifetime(blob_resource))
      token = Token.sign(claims, secret, purpose: :serve_blob, expires_in: expires_in)
      {:ok, base_url <> "/" <> token <> "/" <> name(filename)}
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
