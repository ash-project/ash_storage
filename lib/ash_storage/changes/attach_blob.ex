defmodule AshStorage.Changes.AttachBlob do
  @moduledoc """
  An action change that attaches a pre-uploaded blob, named by a signed blob
  id, to the record.

  In a resource that uses the `AshStorage` extension, write it as
  `change attach_blob(:cover_image, argument: :cover_image_signed_id)`; see
  `AshStorage.Changes.Builtins.attach_blob/2`. The module and its options below
  are what that call expands to.

  Used for direct uploads where the file was uploaded directly to storage
  (e.g. via an S3 presigned URL or Azure Blob SAS URL) and the blob record already
  exists.

      create :create do
        accept [:title]
        argument :cover_image_signed_id, :string, allow_nil?: true

        change attach_blob(:cover_image, argument: :cover_image_signed_id)
      end

  The argument holds a signed blob id from
  `AshStorage.Operations.prepare_direct_upload/3` or
  `AshStorage.Operations.sign_blob_id/4`, signed for this resource and
  attachment. An id that cannot be used here is an
  `Ash.Error.Changes.InvalidArgument` on the argument.

  The blob is confirmed with the service before the record is written: a
  direct upload whose size, content type or checksum is not what was
  declared, or whose size is over the attachment's limit, fails the action
  and is deleted, its blob left pending; see "What the attach compares" in the
  direct uploads guide. The attachment's analyzers and variants then run as for any other attach, which
  downloads the object when an eager analyzer or an eager variant needs its
  bytes. For `has_one_attached`, replaces any existing attachment (purging the
  old file). For `has_many_attached`, appends. Attaching a blob that is already
  attached is a no-op.

  ## Options

  - `:argument` - (required) the name of the signed blob id argument on the
    action
  - `:attachment` - (required) the name of the attachment to attach to
  """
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
