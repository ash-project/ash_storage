defmodule AshStorage.Pipeline.Scope do
  @moduledoc false
  # Who an internal read or write runs as. Every Ash call the pipeline makes
  # takes its options from `to_opts/2`, so the caller's tenant, actor and
  # `authorize?` cannot be dropped on the way.

  defstruct [:actor, :tenant, :authorize?, :tracer, :context]

  @type t :: %__MODULE__{
          actor: term(),
          tenant: term(),
          authorize?: boolean() | nil,
          tracer: module() | [module()] | nil,
          context: map() | nil
        }

  @doc "The scope of a change, built inside a hook from that hook's changeset."
  @spec from_change(Ash.Changeset.t(), Ash.Resource.Change.Context.t() | map()) :: t()
  def from_change(changeset, context) do
    opts = Ash.Context.to_opts(context)
    %{from_opts(opts) | tenant: changeset.tenant || opts[:tenant]}
  end

  @doc "The scope of a calculation, such as a URL calculation."
  @spec from_calculation(map()) :: t()
  def from_calculation(context) do
    %__MODULE__{
      actor: Map.get(context, :actor),
      tenant: Map.get(context, :tenant),
      authorize?: Map.get(context, :authorize?),
      tracer: Map.get(context, :tracer)
    }
  end

  @doc """
  The scope of a direct call that takes Ash options. A `:scope` is expanded
  with `Ash.Scope.to_opts/2`.
  """
  @spec from_opts(keyword()) :: t()
  def from_opts(opts) do
    opts =
      case Keyword.pop(opts, :scope) do
        {nil, opts} -> opts
        {scope, opts} -> apply_scope(scope, opts)
      end

    %__MODULE__{
      actor: opts[:actor],
      tenant: opts[:tenant],
      authorize?: opts[:authorize?],
      tracer: opts[:tracer],
      context: opts[:context]
    }
  end

  # As Ash does for `scope:` on its own functions: explicit options win over
  # the scope's, and the two contexts are merged, explicit keys winning
  defp apply_scope(scope, opts) do
    scope_opts = Ash.Scope.to_opts(scope)
    merged = Keyword.merge(scope_opts, opts)

    if Keyword.has_key?(scope_opts, :context) and Keyword.has_key?(opts, :context) do
      Keyword.put(merged, :context, deep_merge(scope_opts[:context], opts[:context]))
    else
      merged
    end
  end

  # A `nil` context keeps the other. Below that: an empty map keeps the other
  # side, plain maps merge key by key, and anything else, a struct or `nil`
  # included, is taken whole from the right.
  defp deep_merge(left, nil), do: left
  defp deep_merge(nil, right), do: right
  defp deep_merge(left, right), do: merge_values(left, right)

  defp merge_values(left, right) when left == %{}, do: right
  defp merge_values(left, right) when right == %{}, do: left

  defp merge_values(left, right)
       when is_map(left) and is_map(right) and not is_struct(left) and not is_struct(right) do
    Map.merge(left, right, fn _key, l, r -> merge_values(l, r) end)
  end

  defp merge_values(_left, right), do: right

  @doc """
  Options for `AshOban.run_trigger/3` on a blob of `blob_resource`: the
  tenant in the form the data layer stores it, which is what the job's
  arguments can hold, and the actor, which AshOban stores when the trigger has
  an actor persister.
  """
  @spec job_opts(t(), Ash.Resource.t()) :: keyword()
  def job_opts(%__MODULE__{} = scope, blob_resource) do
    [tenant: to_tenant(scope.tenant, blob_resource)]
    |> put_set(:actor, scope.actor)
  end

  @doc "The tenant in the form `resource` stores it, through `Ash.ToTenant`."
  @spec to_tenant(term(), Ash.Resource.t()) :: term()
  def to_tenant(nil, _resource), do: nil
  def to_tenant(tenant, resource), do: Ash.ToTenant.to_tenant(tenant, resource)

  @doc "Sets the tenant when the scope has none."
  @spec put_new_tenant(t(), term()) :: t()
  def put_new_tenant(%__MODULE__{tenant: nil} = scope, tenant), do: %{scope | tenant: tenant}
  def put_new_tenant(%__MODULE__{} = scope, _tenant), do: scope

  @doc """
  The scope of calls that no policy decides, such as whether another row
  references a blob. A domain with `authorize :always` refuses
  `authorize?: false` unless the call has Ash's own private `internal?`. A
  caller's `authorize?: false` comes in as a field of the scope and does not
  get it, so such a domain still refuses the caller.
  """
  @spec unauthorized(t()) :: t()
  def unauthorized(%__MODULE__{context: context} = scope) do
    context = context || %{}
    private = Map.put(context[:private] || %{}, :internal?, true)
    %{scope | authorize?: false, context: Map.put(context, :private, private)}
  end

  @doc """
  Options for `Ash.read/2`, `Ash.create/3` and the like. `actor`, `tenant`
  and `context` are always present; `authorize?` and `tracer` only when set.
  The context marks the call as the library's own (see `context/1`). With
  `authorize?: false` in `extra` the scope is `unauthorized/1`.
  """
  @spec to_opts(t(), keyword()) :: keyword()
  def to_opts(%__MODULE__{} = scope, extra \\ []) do
    scope = if extra[:authorize?] == false, do: unauthorized(scope), else: scope

    [actor: scope.actor, tenant: scope.tenant, context: context(scope)]
    |> put_set(:authorize?, scope.authorize?)
    |> put_set(:tracer, scope.tracer)
    |> Keyword.merge(extra)
  end

  @doc """
  The context of every call the library makes for itself: the caller's shared
  context, and the private marker `AshStorage.Checks.AshStorageInteraction`
  matches. Ash passes only shared context on to nested calls, so the marker
  does not reach what an action on a blob or attachment resource calls in turn.
  """
  @spec context(t()) :: map()
  def context(%__MODULE__{context: context}) do
    context = context || %{}
    Map.put(context, :private, Map.put(context[:private] || %{}, :ash_storage?, true))
  end

  @doc """
  A query for a relationship the library loads for itself. A relationship load
  does not take on the context of the record or query it hangs from, so it is
  marked here.
  """
  @spec related(t(), Ash.Resource.t()) :: Ash.Query.t()
  def related(%__MODULE__{} = scope, resource) do
    resource |> Ash.Query.new() |> Ash.Query.set_context(context(scope))
  end

  defp put_set(opts, _key, nil), do: opts
  defp put_set(opts, key, value), do: opts ++ [{key, value}]
end
