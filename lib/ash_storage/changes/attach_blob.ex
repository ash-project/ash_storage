defmodule AshStorage.Changes.AttachBlob do
  @moduledoc false
  # The change that `AshStorage.Changes.Builtins.attach_blob/2` expands to,
  # which documents it. Options: `:argument`, the name of the signed blob id
  # argument, and `:attachment`, the attachment to attach to; both required.
  use Ash.Resource.Change

  alias AshStorage.Pipeline.Hooks

  @impl true
  def init(opts) do
    with :ok <- validate_opt(opts, :argument),
         :ok <- validate_opt(opts, :attachment) do
      {:ok, opts}
    end
  end

  defp validate_opt(opts, key) do
    if opts[key], do: :ok, else: {:error, "#{key} is required"}
  end

  # sobelow_skip ["DOS.BinToAtom"]
  @impl true
  def change(changeset, opts, context) do
    argument = opts[:argument]
    attachment = opts[:attachment]

    case Ash.Changeset.get_argument(changeset, argument) do
      nil ->
        changeset

      signed_id ->
        Hooks.attach(changeset, context, attachment, {:blob, signed_id},
          argument: argument,
          metadata_keys: {:"#{attachment}_blob", :"#{attachment}_attachment"}
        )
    end
  end
end
