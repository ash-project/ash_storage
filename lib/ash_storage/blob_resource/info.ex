defmodule AshStorage.BlobResource.Info do
  @moduledoc false
  # What a blob resource knows about the rest of the application.

  @doc """
  The attachment resources whose rows reference blobs of `blob_resource`,
  found through the marker module each attachment resource defines.
  """
  @spec attachment_resources(Ash.Resource.t()) :: [Ash.Resource.t()]
  def attachment_resources(blob_resource),
    do: AshStorage.Registry.attachment_resources(blob_resource)

  @doc "The blob resource's `grace_period`, as `{amount, unit}`."
  @spec grace_period(Ash.Resource.t()) :: {pos_integer(), atom()}
  def grace_period(blob_resource),
    do: Spark.Dsl.Extension.get_opt(blob_resource, [:blob], :grace_period, {48, :hour})

  @doc "The blob resource's `variant_timeout`, as `{amount, unit}`."
  @spec variant_timeout(Ash.Resource.t()) :: {pos_integer(), atom()}
  def variant_timeout(blob_resource),
    do: Spark.Dsl.Extension.get_opt(blob_resource, [:blob], :variant_timeout, {15, :minute})

  @doc "The blob resource's `app_url_lifetime`, as `{amount, unit}`."
  @spec app_url_lifetime(Ash.Resource.t()) :: {pos_integer(), atom()}
  def app_url_lifetime(blob_resource),
    do: Spark.Dsl.Extension.get_opt(blob_resource, [:blob], :app_url_lifetime, {1, :hour})

  @doc "The blob resource's `signing_secret`, or `nil`."
  @spec signing_secret(Ash.Resource.t()) :: AshStorage.Token.secret() | nil
  def signing_secret(blob_resource),
    do: Spark.Dsl.Extension.get_opt(blob_resource, [:blob], :signing_secret, nil)

  @doc """
  The blob resource's `base_url`: the one in the application's
  configuration under its `otp_app` when that has the key, else the one in
  the `blob` section, else `nil`. A configured value is not checked here;
  `AshStorage.BlobResource.validate_base_url/1` checks it.
  """
  @spec base_url(Ash.Resource.t()) :: term()
  def base_url(blob_resource) do
    configured =
      case Spark.Dsl.Extension.get_persisted(blob_resource, :otp_app) do
        nil -> :error
        otp_app -> otp_app |> Application.get_env(blob_resource, []) |> fetch_base_url()
      end

    case configured do
      {:ok, value} -> value
      :error -> Spark.Dsl.Extension.get_opt(blob_resource, [:blob], :base_url, nil)
    end
  end

  defp fetch_base_url(config) when is_list(config), do: Keyword.fetch(config, :base_url)
  defp fetch_base_url(_config), do: :error

  @doc "The services the blob resource declares, in the order of its `services` section."
  @spec services(Ash.Resource.t() | Spark.Dsl.t()) :: [AshStorage.ServiceDefinition.t()]
  def services(blob_resource),
    do: Spark.Dsl.Extension.get_entities(blob_resource, [:services])

  @doc "A `grace_period`, `variant_timeout` or `app_url_lifetime` in seconds."
  @spec seconds({pos_integer(), atom()}) :: pos_integer()
  def seconds({amount, unit}) do
    amount *
      case unit do
        :second -> 1
        :minute -> 60
        :hour -> 3_600
        :day -> 86_400
        :week -> 604_800
      end
  end
end
