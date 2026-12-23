defmodule AshStorage.Service.Mirror do
  @moduledoc """
  A storage service that keeps a file in several registered services of the
  same blob resource, for redundancy.

  ## Configuration

  A Mirror names its children: a `primary:` and its `mirrors:`, each a
  service the blob resource declares.

      services do
        service :primary, {AshStorage.Service.S3, bucket: "primary"}
        service :backup, {AshStorage.Service.S3, bucket: "backup", region: "eu-west-1"}
        service :durable, {AshStorage.Service.Mirror, primary: :primary, mirrors: [:backup]}
      end

  Hosts name the Mirror (`service :durable`), and a blob's row holds its
  name. Each child is resolved by its name each time the Mirror calls it, so
  a child defined in the configuration is the one the configuration gives,
  and a child with `:tenant_opts` gets the same tenant as the Mirror. A
  child that is not declared, the Mirror itself, another Mirror, or a child
  named twice is reported when the resource compiles, for a Mirror in its
  `services` section, and by `AshStorage.Services.validate!/1`, for one in
  the configuration. A child that resolves to a Mirror when the Mirror is
  used fails the call with `AshStorage.Error.Invalid`, whose reason is
  `{:mirror_as_child, name}`, before any child is called. A Mirror that
  the configuration names among its children fails the same way, with
  the reason `{:service_cycle, name}` that `AshStorage.Services.child/2`
  gives.

  Only a Mirror reads `:mirrors` and `:services`: either option on the
  definition of another service is reported in the same two places.

  ## Semantics

  | Operation | Behaviour |
  |---|---|
  | `upload/3` | The primary, then each mirror in order. The first error stops it and is returned. |
  | `delete/2` | Every child, whatever the others answer; then the first error, if any. |
  | `stream/3`, `head/2` | The primary; at `AshStorage.Error.NotFound` the next child. Other errors are returned as they are. |
  | `url/3` | The primary's; an error when the primary does not grant `:url`. |

  A Mirror grants `:logical_checksum`, `:range` and `:serve_by_key` each
  when every child grants it, since a read can fall through to any of
  them, and `:url` and
  `:url_disposition` each when the primary grants it, since its URLs are the
  primary's. It grants no other capability, so it takes no direct uploads:
  `AshStorage.Operations.prepare_direct_upload/3` returns
  `AshStorage.Error.Unsupported` for an attachment on a Mirror.

  ## Direct uploads

  A direct upload goes from the client to one service. To a Mirror it
  would reach one child, and nothing would copy it to the others, so the
  Mirror would hold a file that only one of its children has. An
  attachment that is mirrored is uploaded through the application, with
  `AshStorage.Operations.attach/4` or an `attach_file/2` change, which
  writes to every child. An attachment that takes direct uploads names a
  service that grants `:direct_upload` instead of a Mirror.

  ## Partial-failure cleanup

  If `upload/3` fails on a child, the Mirror deletes the file again from the
  children that stored it, each with the state it returned, and returns the
  error. An attach whose upload fails also removes its blob again, and that
  delete goes to every child. A `delete/2` that fails on a child leaves the blob marked for
  purge, and a later purge tries every child again.

  ## A blob's row names the Mirror

  A blob's row holds the name the Mirror is declared under, and every
  operation on the blob resolves that name, so a purge that starts from the
  row, the `:purge_blob` job or `AshStorage.Operations.purge_marked/2`,
  reaches every child as it is configured then.

  ## State

  The Mirror keeps its children's states, each under the child's name, and
  hands each child the entry under its name as `ctx.state`, whatever its
  role is now:

      %{"primary" => primary_state, "backup" => backup_state}

  A child that keeps no state has no key, and a Mirror whose children keep
  none keeps no state. Since the entries follow the names, swapping the
  primary and a mirror keeps every child's state. Renaming a child means
  moving its entry in the rows' state, as renaming any service means moving
  its rows.

  ## Options

  - `:primary` - (required) the name of the service that reads go to first
  - `:mirrors` - the names of the services that hold copies, in order
    (default: `[]`)
  """

  use AshStorage.Service

  alias AshStorage.Error.NotFound
  alias AshStorage.Service.Context
  alias AshStorage.Services

  @doc false
  # What is wrong with a service that is not a Mirror and is defined with a
  # Mirror's options: they would be ignored, and the copies with them
  @spec stray_option_problems(atom(), module(), keyword()) :: [String.t()]
  def stray_option_problems(_name, __MODULE__, _opts), do: []

  def stray_option_problems(name, module, opts) do
    for key <- [:mirrors, :services], Keyword.has_key?(opts, key) do
      "#{inspect(name)} is defined with `#{inspect(key)}`, which #{inspect(module)} does " <>
        "not read: only #{inspect(__MODULE__)} keeps copies. Declare a Mirror that names it, " <>
        "`service :durable, {#{inspect(__MODULE__)}, primary: #{inspect(name)}, mirrors: [:other]}`"
    end
  end

  @doc false
  # What is wrong with the Mirror declared as `name` with `opts`, given the
  # declared names and the module each is defined with (`nil` when unknown)
  @spec problems(atom(), keyword(), [atom()], (atom() -> module() | nil)) :: [String.t()]
  def problems(name, opts, declared, module_of) do
    primary = Keyword.get(opts, :primary)
    mirrors = Keyword.get(opts, :mirrors, [])

    cond do
      Keyword.has_key?(opts, :services) ->
        [
          "the Mirror #{inspect(name)} lists its children under `:services`; name them " <>
            "instead, `primary: :name, mirrors: [:other]`"
        ]

      not is_atom(primary) or is_nil(primary) or not is_list(mirrors) or
          not Enum.all?(mirrors, &is_atom/1) ->
        [
          "the Mirror #{inspect(name)} needs `primary:` with the name of a declared service, " <>
            "and `mirrors:` with a list of names"
        ]

      true ->
        children = [primary | mirrors]

        twice =
          for {child, count} <- Enum.frequencies(children), count > 1 do
            "the Mirror #{inspect(name)} names #{inspect(child)} more than once"
          end

        Enum.flat_map(Enum.uniq(children), &child_problems(name, &1, declared, module_of)) ++
          twice
    end
  end

  defp child_problems(name, name, _declared, _module_of),
    do: ["the Mirror #{inspect(name)} names itself as a child"]

  defp child_problems(name, child, declared, module_of) do
    cond do
      child not in declared ->
        [
          "the Mirror #{inspect(name)} names #{inspect(child)}, which the blob resource " <>
            "does not declare"
        ]

      module_of.(child) == __MODULE__ ->
        [
          "the Mirror #{inspect(name)} names #{inspect(child)}, which is a Mirror; a Mirror's " <>
            "children cannot be Mirrors"
        ]

      true ->
        []
    end
  end

  # A checksum of the bytes holds for the Mirror only if every child gives
  # back what it was given, and a range, or a read by key alone, only if
  # every child can do it: a read can fall through to any. A URL is the
  # primary's. A child that is a Mirror, which is refused, grants nothing
  # here, so that a Mirror naming itself is not asked again; nor do children
  # not given as names, which `problems/4` reports.
  @impl true
  def capabilities(%Context{service_opts: opts} = ctx) do
    with true <- names?(opts),
         {:ok, children} <- children(ctx, :capabilities) do
      [{primary, primary_ctx} | _] = children

      every_child =
        Enum.filter([:logical_checksum, :range, :serve_by_key], fn capability ->
          Enum.all?(children, fn {module, child_ctx} ->
            AshStorage.Pipeline.Service.granted?(module, child_ctx, capability)
          end)
        end)

      # URLs are the primary's
      primary_only =
        Enum.filter([:url, :url_disposition], fn capability ->
          AshStorage.Pipeline.Service.granted?(primary, primary_ctx, capability)
        end)

      every_child ++ primary_only
    else
      _ -> []
    end
  end

  defp names?(opts) do
    mirrors = Keyword.get(opts, :mirrors, [])
    is_atom(Keyword.get(opts, :primary)) and is_list(mirrors) and Enum.all?(mirrors, &is_atom/1)
  end

  @impl true
  def upload(key, %AshStorage.Service.Source{} = source, %Context{} = ctx) do
    with {:ok, children} <- children(ctx, :upload),
         {:ok, states} <- upload_children(children, key, source) do
      {:ok, if(states == %{}, do: %{}, else: %{state: states})}
    end
  end

  # Each child in order, and the states they kept by child name: a key only
  # for a child that kept one. At a child's error the children that stored
  # the file are deleted again, each with the state it returned, so that a
  # child that needs its state to delete gets it; then the error is returned.
  defp upload_children(children, key, source) do
    result =
      Enum.reduce_while(children, {:ok, [], %{}}, fn {module, child_ctx}, {:ok, stored, states} ->
        case AshStorage.Pipeline.Service.upload(module, key, source, child_ctx) do
          {:ok, state} ->
            states =
              if state,
                do: Map.put(states, Atom.to_string(child_ctx.service), state),
                else: states

            {:cont, {:ok, [{module, %{child_ctx | state: state}} | stored], states}}

          {:error, _} = error ->
            {:halt, {error, stored}}
        end
      end)

    case result do
      {:ok, _stored, states} ->
        {:ok, states}

      {error, stored} ->
        Enum.each(stored, fn {module, child_ctx} -> module.delete(key, child_ctx) end)
        error
    end
  end

  # The Mirror grants `:range` only when every child does, so the option
  # can be passed to whichever child has the file
  @impl true
  def stream(key, %Context{} = ctx, opts),
    do:
      first_found(ctx, :stream, key, fn module, child_ctx ->
        module.stream(key, child_ctx, opts)
      end)

  @impl true
  def head(key, %Context{} = ctx),
    do: first_found(ctx, :head, key, fn module, child_ctx -> module.head(key, child_ctx) end)

  @impl true
  def delete(key, %Context{} = ctx) do
    with {:ok, children} <- children(ctx, :delete) do
      children
      |> Enum.map(fn {module, child_ctx} -> module.delete(key, child_ctx) end)
      |> Enum.find(:ok, &match?({:error, _}, &1))
    end
  end

  @impl true
  def url(key, %Context{} = ctx, %AshStorage.Service.UrlOptions{} = options) do
    with {:ok, [{module, child_ctx} | _]} <- children(ctx, :url) do
      AshStorage.Pipeline.Service.url(module, key, child_ctx, options)
    end
  end

  # The children, primary first, each resolved by name with its context and
  # its entry of the Mirror's state. A child that resolves to a Mirror, this
  # one or another, is an error before any child is called: calling it could
  # recurse without end.
  defp children(%Context{service_opts: opts} = ctx, operation) do
    names = [Keyword.get(opts, :primary) | Keyword.get(opts, :mirrors, [])]

    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, children} ->
      case Services.child(ctx, name) do
        {:ok, {__MODULE__, _child_ctx}} ->
          {:halt,
           {:error,
            %AshStorage.Error.Invalid{
              service: ctx.service,
              operation: operation,
              reason: {:mirror_as_child, to_string(name)}
            }}}

        {:ok, {module, child_ctx}} ->
          child_ctx = %{child_ctx | state: Map.get(ctx.state || %{}, Atom.to_string(name))}
          {:cont, {:ok, children ++ [{module, child_ctx}]}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  # The first child's answer that is not NotFound, or NotFound from the
  # Mirror when every child answers it
  defp first_found(ctx, operation, key, fun) do
    with {:ok, children} <- children(ctx, operation) do
      Enum.reduce_while(children, not_found(ctx, operation, key), fn {module, child_ctx}, acc ->
        case fun.(module, child_ctx) do
          {:error, %NotFound{}} -> {:cont, acc}
          result -> {:halt, result}
        end
      end)
    end
  end

  defp not_found(ctx, operation, key),
    do: {:error, %NotFound{service: ctx.service, operation: operation, key: key}}
end
