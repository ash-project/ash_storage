defmodule AshStorage.Changes.HandleDependentAttachments do
  @moduledoc false
  use Ash.Resource.Change

  alias AshStorage.Pipeline
  alias AshStorage.Pipeline.{Hooks, Scope}

  @impl true
  def change(changeset, _opts, context) do
    if changeset.action.soft? do
      changeset
    else
      nested? = Hooks.nested?(changeset)

      changeset
      # Unlink the attachments before the record's DELETE, in the same
      # transaction: the owner foreign key acts at that DELETE, so with
      # NO ACTION or RESTRICT it would refuse while the rows exist, and with
      # CASCADE it would remove the rows this change is about to unlink. A
      # failed destroy rolls the unlink back, the marks with it.
      |> Ash.Changeset.before_action(fn changeset ->
        scope = Scope.from_change(changeset, context)

        with {:ok, found} <- prefetch(changeset.data, scope),
             {:ok, marked} <- unlink_all(found, scope) do
          Ash.Changeset.put_context(changeset, :__ash_storage_unlinked__, marked)
        else
          {:error, error} -> Ash.Changeset.add_error(changeset, error)
        end
      end)
      |> Ash.Changeset.after_action(fn changeset, record ->
        marked = changeset.context[:__ash_storage_unlinked__] || []
        {:ok, Hooks.keep_marked(record, marked, nested?)}
      end)
      |> Hooks.purge_after_transaction(context)
    end
  end

  @impl true
  def atomic(changeset, opts, context) do
    {:ok, change(changeset, opts, context)}
  end

  defp prefetch(record, scope) do
    record.__struct__
    |> AshStorage.Info.attachments()
    |> Enum.filter(&(&1.dependent in [:purge, :detach]))
    |> Enum.reduce_while({:ok, []}, fn attachment_def, {:ok, acc} ->
      with {:ok, target} <- Pipeline.resolve(record.__struct__, attachment_def.name),
           {:ok, attachments} <- Pipeline.attachments(record, target, scope) do
        {:cont, {:ok, acc ++ [{target, attachments}]}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp unlink_all(found, scope) do
    Enum.reduce_while(found, {:ok, []}, fn {target, attachments}, {:ok, acc} ->
      case Pipeline.unlink(attachments, target.attachment.dependent, target, scope) do
        {:ok, %{marked: marked}} -> {:cont, {:ok, acc ++ Enum.map(marked, &{&1, target})}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end
end
