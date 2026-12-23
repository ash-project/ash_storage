defmodule AshStorage.Pipeline.State do
  @moduledoc false
  # A blob's `ash_storage` map, the library's bookkeeping on the blob, and the
  # one place that writes it with `pending_analyzers`.
  #
  #     %{
  #       "v" => 1,
  #       "analyzers" => %{"dimensions" => %{"status" => "complete"},
  #                        "file_info" => %{"status" => "error", "error" => "..."}},
  #       "service" => %{...},
  #       "ext" => %{"<name>" => %{...}}
  #     }
  #
  # `"service"` is the state the blob's service returned from `upload/3`,
  # opaque to the library; it is written when the blob is stored, when a
  # variant's generation ends, and by `AshStorage.BlobState.update_service/3`
  # for an extension, and nowhere else.
  #
  # The functions over the map are pure. `update/3` reads the row again under
  # the lock on it, inside a transaction where the data layer has them, so
  # that two writers that start from one stale copy of the blob do not undo
  # each other's work. ETS and Mnesia have no row locks: there it is a plain
  # read, change and write.

  alias AshStorage.Pipeline.{Lock, Rows, Scope}

  @version 1

  @doc "The blob's map, or an empty one of the current version."
  @spec read(struct() | map() | nil) :: map()
  def read(%{ash_storage: state}), do: read(state)

  def read(state) when is_map(state) and not is_struct(state),
    do: Map.put_new(state, "v", @version)

  def read(_), do: %{"v" => @version}

  @doc "The state the blob's service keeps for it, or `nil`."
  @spec service(struct() | map() | nil) :: map() | nil
  def service(blob_or_state), do: blob_or_state |> read() |> Map.get("service")

  @doc "The map with the service's state `service_state`; `nil` removes it."
  @spec put_service(map(), map() | nil) :: map()
  def put_service(state, nil), do: state |> read() |> Map.delete("service")
  def put_service(state, service_state), do: state |> read() |> Map.put("service", service_state)

  @doc """
  The map with the window of a direct upload: the Unix second at which the
  target stops accepting the upload. Written when the upload is prepared;
  its presence tells confirmation that the size was declared.
  """
  @spec put_upload(map(), integer()) :: map()
  def put_upload(state, expires_at),
    do: state |> read() |> Map.put("upload", %{"expires_at" => expires_at})

  @doc "The window of a prepared direct upload, or `nil`."
  @spec upload(struct() | map() | nil) :: map() | nil
  def upload(blob_or_state), do: blob_or_state |> read() |> Map.get("upload")

  @doc "The analyzer entries, by name."
  @spec analyzers(struct() | map()) :: map()
  def analyzers(blob_or_state), do: blob_or_state |> read() |> Map.get("analyzers", %{})

  @doc "The entry of the analyzer `name`, or `nil`."
  @spec analyzer(struct() | map(), String.t()) :: map() | nil
  def analyzer(blob_or_state, name), do: Map.get(analyzers(blob_or_state), name)

  @doc "The map with `entry` for the analyzer `name`."
  @spec put_analyzer(map(), String.t(), map()) :: map()
  def put_analyzer(state, name, entry) do
    state = read(state)
    Map.put(state, "analyzers", Map.put(Map.get(state, "analyzers", %{}), name, entry))
  end

  @doc """
  `value` with every map key, at any depth, as a string, so that a result
  reads the same from every data layer.
  """
  @spec stringify_keys(term()) :: term()
  def stringify_keys(%{__struct__: _} = struct), do: struct

  def stringify_keys(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key_text(key), stringify_keys(value)} end)

  def stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  def stringify_keys(other), do: other

  defp key_text(key) when is_binary(key), do: key
  defp key_text(key) when is_atom(key), do: Atom.to_string(key)
  defp key_text(key) when is_number(key), do: to_string(key)
  defp key_text(key), do: inspect(key)

  @doc "Whether an analyzer entry is `\"pending\"`."
  @spec pending_analyzers?(struct() | map()) :: boolean()
  def pending_analyzers?(blob_or_state) do
    Enum.any?(analyzers(blob_or_state), fn {_name, entry} -> entry["status"] == "pending" end)
  end

  @doc """
  Reads `blob` again under the lock on its row and writes what `fun` makes of
  the fresh row: `{:ok, changes}` with the attributes to write, `:unchanged`
  to write nothing, or `{:error, reason}`. Returns the blob as written.

  Runs in `Ash.transact/3`, so the write's notification is handled as Ash
  handles that of any action inside it: outside a transaction it is sent
  once the transaction has committed; inside an action's transaction, or one
  opened with `Ash.transact/3`, it is held until that one commits and
  dropped if it rolls back; inside `Repo.transaction/1`, or another
  transaction not opened through Ash, it is not sent, and Ash logs it as
  missed.
  """
  @spec update(struct(), Scope.t(), (struct() -> {:ok, map()} | :unchanged | {:error, term()})) ::
          {:ok, struct()} | {:error, term()}
  def update(blob, %Scope{} = scope, fun) do
    # The result travels wrapped, so that an error does not roll back a
    # transaction the caller opened; nothing is written before one
    blob.__struct__
    |> Ash.transact(fn -> {:done, locked_update(blob, scope, fun)} end)
    |> case do
      {:ok, {:done, result}} -> result
      {:error, _} = error -> error
    end
  end

  defp locked_update(blob, scope, fun) do
    with {:ok, fresh} <- Lock.blob(blob, scope) do
      case fun.(fresh) do
        {:ok, changes} -> Rows.update_blob(fresh, :update_blob, changes, Scope.to_opts(scope))
        :unchanged -> {:ok, fresh}
        {:error, _} = error -> error
      end
    end
  end
end
