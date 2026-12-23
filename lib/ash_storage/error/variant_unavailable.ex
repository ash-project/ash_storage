defmodule AshStorage.Error.VariantUnavailable do
  @moduledoc """
  A variant that could not be had for its source blob.

  A caller sees it from `AshStorage.Operations.ensure_variant/4`, from an
  attach that generates the attachment's `generate: :eager` variants,
  inside `Ash.Error.Invalid`, and as the error of a `:generate_variant`
  job.

  - `:blob_id` - the primary key of the source blob
  - `:variant` - the variant's name
  - `:reason` - why:
    - `:in_progress` - another call is generating it, and did not finish
      within the wait of `ensure_variant/4`
    - `:transform_failed` - the transform returned an error, an exception
      included, or returned something the library refuses, such as a
      content type that is not a media type; `:detail` says what
  - `:detail` - for `:transform_failed`, the text of the transform's error
    or of the refusal, as the variant's row keeps it: the message of an
    exception, a string as it is, the `inspect` of any other term, cut to
    500 characters; `nil` otherwise

  What a transform returns as its error is kept on the variant's row and
  shown in this error, so in the record of a `:generate_variant` job and
  in logs as well. A transform should not return the file's contents or a
  secret in it.

  `ensure_variant/4` answers `{:ok, nil}` for a file the variant does not
  accept. A download or an upload that fails while the variant is
  generated returns the error of the service, not this one, and a
  transform that raises raises to the caller.
  """
  use Splode.Error, fields: [:blob_id, :variant, :reason, :detail], class: :invalid

  @type reason :: :in_progress | :transform_failed

  @type t :: %__MODULE__{
          blob_id: term(),
          variant: atom() | String.t() | nil,
          reason: reason() | nil,
          detail: String.t() | nil
        }

  @impl true
  def message(error) do
    "the variant #{inspect(error.variant)} of the blob #{inspect(error.blob_id)} " <>
      "is not available: #{inspect(error.reason)}" <>
      if(is_binary(error.detail), do: ", #{error.detail}", else: "")
  end

  @doc false
  # The error a caller sees for what generating `variant` of `source_blob`
  # returned: a wait that ran out and a transform's failure, which
  # `AshStorage.VariantGenerator` marks, become this error; a blob that is
  # gone, `Ash.Error.Query.NotFound`. Anything else, such as the error of a
  # service or of an action, stays as it is.
  @spec from(term(), struct(), atom() | String.t()) :: term()
  def from(:variant_in_progress, source_blob, variant),
    do: new(source_blob, variant, :in_progress, nil)

  def from({:transform_failed, detail}, source_blob, variant) when is_binary(detail),
    do: new(source_blob, variant, :transform_failed, detail)

  def from(:blob_not_found, %resource{}, _variant),
    do: Ash.Error.Query.NotFound.exception(resource: resource)

  def from(reason, _source_blob, _variant), do: reason

  defp new(source_blob, variant, reason, detail) do
    %__MODULE__{
      blob_id: AshStorage.Pipeline.BlobKey.value(source_blob),
      variant: variant,
      reason: reason,
      detail: detail
    }
  end
end
