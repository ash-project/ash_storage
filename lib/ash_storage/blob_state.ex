defmodule AshStorage.BlobState do
  @moduledoc """
  State that an extension of AshStorage, such as a service that encrypts
  files, keeps on a blob.

  Each extension has a namespace of its own on the blob, under a name such as
  `"encryption"`, inside the blob's private `ash_storage` attribute. It holds a
  map with string keys and plain values: strings, numbers, booleans, `nil`,
  and lists and maps of them. An extension reads and writes only its own
  namespace through this module; the rest of `ash_storage` is the library's.

      {:ok, blob} =
        AshStorage.BlobState.update_ext(blob, "encryption", fn state ->
          Map.put(state, "key_id", key_id)
        end)

      {:ok, %{"key_id" => key_id}} = AshStorage.BlobState.fetch_ext(blob, "encryption")

  A name is text of lowercase letters, digits and underscores that starts
  with a letter, given as a string or an atom.

  There is no way to write a namespace when the blob is created: write it
  once the blob exists.
  """

  alias AshStorage.Pipeline.{Scope, State}

  @name_format ~r/\A[a-z][a-z0-9_]*\z/

  @doc """
  The namespace `name` of `blob`, or `:error` when the blob has none, or its
  `ash_storage` attribute is not loaded or not readable.
  """
  @spec fetch_ext(struct(), String.t() | atom()) :: {:ok, map()} | :error
  def fetch_ext(blob, name) do
    name = name!(name)

    case Map.get(blob, :ash_storage) do
      state when is_map(state) and not is_struct(state) ->
        state |> State.read() |> Map.get("ext", %{}) |> Map.fetch(name)

      _ ->
        :error
    end
  end

  @doc """
  Replaces the namespace `name` of `blob` with what `fun` returns for its
  current value: `%{}` when there is none. `fun` returns the new map, or
  `nil` to remove the namespace.

  `fun` gets the value on the blob's row as it is now, not as `blob` holds
  it: the row is read again under the lock on it, inside a transaction, where
  the data layer has them, so that two updates at once both land. On ETS and
  Mnesia it is a read and a write without a lock. `fun` may run while that
  lock is held, so keep it short and free of calls to other services.

  Returns the blob as written. The read and the write, through the blob
  resource's `:update_blob` action, are marked as the library's calls (see
  `AshStorage.Checks.AshStorageInteraction`): authorize the caller before
  you call this. The write's notification is that of the `:update_blob`
  action, sent as Ash sends any action's: once the write has committed, or,
  inside a transaction (an action's, or one opened with `Ash.transact/3`),
  once that transaction commits, and not at all if it rolls back. Inside a
  transaction opened on the data layer directly it is not sent, and Ash logs
  it as missed. The options:

  - `:actor` - the actor performing the operation
  - `:tenant` - the tenant
  - `:authorize?` - whether to run authorization
  - `:context` - context for the action
  - `:scope` - a value implementing `Ash.Scope.ToOpts` that supplies the
    options above; options given explicitly win over the scope's

  Raises `ArgumentError` for a name that breaks the rule above, or when
  `fun` returns something other than such a map or `nil`.
  """
  @spec update_ext(struct(), String.t() | atom(), (map() -> map() | nil), keyword()) ::
          {:ok, struct()} | {:error, term()}
  def update_ext(blob, name, fun, opts \\ []) when is_function(fun, 1) do
    name = name!(name)

    State.update(blob, Scope.from_opts(opts), fn fresh ->
      state = State.read(fresh)
      current = state |> Map.get("ext", %{}) |> Map.get(name)

      case fun.(current || %{}) do
        value when value == current ->
          :unchanged

        nil ->
          {:ok, %{ash_storage: put_ext(state, name, nil)}}

        value ->
          check_value!(name, value)
          {:ok, %{ash_storage: put_ext(state, name, value)}}
      end
    end)
  end

  defp put_ext(state, name, value) do
    ext = Map.get(state, "ext", %{})
    ext = if is_nil(value), do: Map.delete(ext, name), else: Map.put(ext, name, value)

    if ext == %{}, do: Map.delete(state, "ext"), else: Map.put(state, "ext", ext)
  end

  defp name!(name) when is_atom(name) and not is_nil(name), do: name!(Atom.to_string(name))

  defp name!(name) when is_binary(name) do
    if Regex.match?(@name_format, name) do
      name
    else
      raise ArgumentError,
            "an extension's name is lowercase letters, digits and underscores, " <>
              "starting with a letter; got: #{inspect(name)}"
    end
  end

  defp name!(name) do
    raise ArgumentError, "an extension's name is a string or an atom; got: #{inspect(name)}"
  end

  defp check_value!(name, value) do
    if is_map(value) and not is_struct(value) and plain?(value) do
      :ok
    else
      raise ArgumentError,
            "the state of the extension #{inspect(name)} must be a map with string keys " <>
              "and plain values, or nil; got: #{inspect(value)}"
    end
  end

  defp plain?(map) when is_map(map) and not is_struct(map),
    do: Enum.all?(map, fn {key, value} -> is_binary(key) and plain?(value) end)

  defp plain?(list) when is_list(list), do: Enum.all?(list, &plain?/1)

  defp plain?(value),
    do: is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value)
end
