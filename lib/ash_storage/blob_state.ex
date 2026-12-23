defmodule AshStorage.BlobState do
  @moduledoc """
  State that an extension of AshStorage, such as a service that encrypts
  files, keeps on a blob.

  Each extension has a namespace of its own on the blob, under a name such as
  `"encryption"`, inside the blob's private `ash_storage` attribute. It holds a
  map with string keys and plain values: strings, numbers, booleans, `nil`,
  and lists and maps of them. An extension reads and writes only its own
  namespace through this module; the rest of `ash_storage` is the library's.
  A string must be valid UTF-8: encode raw bytes, such as a key, for
  example with Base64.

      {:ok, blob} =
        AshStorage.BlobState.update_ext(blob, "encryption", fn state ->
          Map.put(state, "key_id", key_id)
        end)

      {:ok, %{"key_id" => key_id}} = AshStorage.BlobState.fetch_ext(blob, "encryption")

  A name is text of lowercase letters, digits and underscores that starts
  with a letter, given as a string or an atom.

  There is no way to write a namespace when the blob is created: write it
  once the blob exists.

  The state of the blob's service, what its `upload/3` returned as
  `:state`, is apart from the namespaces. The service gets it in
  `ctx.state`, and `update_service/3` rewrites it, for example to wrap a
  file's key with another key before the old one is retired.

  The state and the namespaces can hold secrets, such as a file's wrapped
  key: do not log them, or put them in an error. `inspect/1` of a blob
  leaves its `ash_storage` attribute out, but a value read from it, or a
  changeset that sets it, shows what it holds.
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

  @doc """
  Replaces the state of `blob`'s service, what its `upload/3` returned as
  `:state` and every later call gets in `ctx.state`, with what `fun`
  returns for it.

  `fun` gets the whole state as the blob's row holds it now, or `nil` when
  the service kept none, and returns the new state: a map with string keys
  and plain values, as `update_ext/4` takes; a string must be valid UTF-8,
  so encode raw bytes, for example with Base64. Returning what it got
  writes nothing, `nil` for a blob without a state included. `nil` for a
  blob that has a state is refused, since it would throw the state away.
  A service that wraps others, such as `AshStorage.Service.Mirror`, keeps
  their states inside the state of the composite, and `fun` finds the
  entry it changes.

  The library cannot check that the service can read the new state: a
  wrong one can make the file unreadable for good.

  Each row has a separate state, and a variant is a separate blob, so
  rewriting the state of every file of a service means rewriting each
  blob, variants included. The read under the lock, the write, the
  options, what is returned and the notification are those of
  `update_ext/4`.

  Raises `ArgumentError` when `fun` returns something other than such a
  map, or `nil` for a blob that has a state. The message says what is
  wrong without any part of the value.
  """
  @spec update_service(struct(), (map() | nil -> map() | nil), keyword()) ::
          {:ok, struct()} | {:error, term()}
  def update_service(blob, fun, opts \\ []) when is_function(fun, 1) do
    State.update(blob, Scope.from_opts(opts), fn fresh ->
      state = State.read(fresh)
      current = State.service(state)

      case fun.(current) do
        value when value == current ->
          :unchanged

        nil ->
          raise ArgumentError,
                "the state of a service cannot be replaced with nil: that would throw it away"

        value ->
          if problem = problem(value) do
            raise ArgumentError,
                  "the state of a service must be a map with string keys and plain values; " <>
                    "got #{problem}"
          end

          {:ok, %{ash_storage: State.put_service(state, value)}}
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
    if problem = problem(value) do
      raise ArgumentError,
            "the state of the extension #{inspect(name)} must be a map with string keys " <>
              "and plain values, or nil; got #{problem}"
    end
  end

  # What keeps a value from being a map with string keys and plain values,
  # said without any part of the value, or nil when nothing does
  defp problem(map) when is_map(map) and not is_struct(map) do
    Enum.find_value(map, fn {key, value} ->
      if text?(key), do: value_problem(value), else: "a map with a key that is not a string"
    end)
  end

  defp problem(value), do: "#{kind(value)}, not a map"

  defp value_problem(map) when is_map(map) and not is_struct(map), do: problem(map)
  defp value_problem(list) when is_list(list), do: Enum.find_value(list, &value_problem/1)

  defp value_problem(binary) when is_binary(binary),
    do: if(String.valid?(binary), do: nil, else: "a string that is not valid UTF-8")

  defp value_problem(value) when is_number(value) or is_boolean(value) or is_nil(value),
    do: nil

  defp value_problem(value), do: "a value that is #{kind(value)}"

  defp text?(key), do: is_binary(key) and String.valid?(key)

  defp kind(%struct{}), do: "a struct #{inspect(struct)}"
  defp kind(value) when is_binary(value), do: "a string"
  defp kind(value) when is_atom(value), do: "an atom"
  defp kind(value) when is_tuple(value), do: "a tuple"
  defp kind(value) when is_list(value), do: "a list"
  defp kind(value) when is_number(value), do: "a number"
  defp kind(value) when is_function(value), do: "a function"
  defp kind(value) when is_pid(value), do: "a pid"
  defp kind(value) when is_reference(value), do: "a reference"
  defp kind(_value), do: "a term of another type"
end
