defmodule AshStorage.Changes.Purge do
  @moduledoc false
  use Ash.Resource.Change

  alias AshStorage.Pipeline
  alias AshStorage.Pipeline.{Hooks, Scope}

  @impl true
  def init(opts), do: {:ok, opts}

  # sobelow_skip ["DOS.BinToAtom"]
  @impl true
  def change(changeset, opts, context) do
    attachment_name = opts[:attachment_name]
    nested? = Hooks.nested?(changeset)

    changeset
    |> Ash.Changeset.after_action(fn changeset, record ->
      scope = Scope.from_change(changeset, context)
      blob_id = Ash.Changeset.get_argument(changeset, :blob_id)
      all? = Ash.Changeset.get_argument(changeset, :all) || false

      with {:ok, target} <- Pipeline.resolve(record.__struct__, attachment_name),
           {:ok, attachments} <- Pipeline.attachments(record, target, scope),
           {:ok, to_purge} <- Pipeline.select(attachments, target, blob_id, all?),
           {:ok, %{attachments: purged, marked: marked}} <-
             Pipeline.unlink(to_purge, :purge, target, scope) do
        {:ok,
         record
         |> Ash.Resource.put_metadata(:"#{attachment_name}_purged", purged)
         |> Hooks.keep_marked(Enum.map(marked, &{&1, target}), nested?)}
      end
    end)
    |> Hooks.purge_after_transaction(context)
  end
end
