defmodule AshStorage.Calculations.BlobUrl do
  @moduledoc false
  # The URL of a blob for the URL calculations, from the service its row
  # names. A row whose service cannot be resolved, a service that does not
  # grant `:url`, or an error from its `url/3` fails the calculation with
  # that error, for every record it is loaded on.

  alias AshStorage.Pipeline.{Scope, Target}

  @doc "Runs `fun`, which builds a calculation's values with `url!/3`."
  @spec values((-> [term()])) :: {:ok, [term()]} | {:error, term()}
  def values(fun) do
    {:ok, fun.()}
  catch
    {__MODULE__, error} -> {:error, error}
  end

  @doc "The URL of `blob`; inside `values/1` only."
  @spec url!(struct(), Scope.t(), Target.t() | nil) :: String.t()
  def url!(blob, %Scope{} = scope, target) do
    # the blob's filename and content type are hints: the service's default
    # disposition stands
    options = %AshStorage.Service.UrlOptions{
      filename: blob.filename,
      content_type: blob.content_type
    }

    with {:ok, {service_mod, ctx}} <- AshStorage.Pipeline.Service.for_blob(blob, scope, target),
         ctx = %{ctx | content_type: blob.content_type, filename: blob.filename},
         {:ok, url} <- AshStorage.Pipeline.Service.url(service_mod, blob.key, ctx, options) do
      url
    else
      {:error, error} -> fail!(error)
    end
  end

  @doc """
  Whether `error` says that a blob's service cannot be resolved: a name
  the blob resource does not declare, or a definition that cannot be
  applied, such as one that needs a tenant the call does not have.
  """
  @spec unresolvable?(term()) :: boolean()
  def unresolvable?(%AshStorage.Error.UnknownService{}), do: true
  def unresolvable?(%AshStorage.Error.Invalid{operation: :resolve}), do: true
  def unresolvable?(_error), do: false

  @doc "Fails the calculation with `error`; inside `values/1` only."
  @spec fail!(term()) :: no_return()
  def fail!(error), do: throw({__MODULE__, error})
end
