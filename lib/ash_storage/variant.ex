defmodule AshStorage.Variant do
  @moduledoc """
  Behaviour for file variants that transform files into other files.

  Variants generate transformed versions of uploaded files — image thumbnails,
  PDF previews, video thumbnails, format conversions, etc.

  ## Implementing a Variant

      defmodule MyApp.Storage.Thumbnail do
        @behaviour AshStorage.Variant

        @impl true
        def accept?(content_type), do: String.starts_with?(content_type, "image/")

        @impl true
        def transform(source_path, dest_path, opts) do
          width = Keyword.get(opts, :width, 200)
          height = Keyword.get(opts, :height, 200)
          # Use an image library to resize
          Image.thumbnail!(source_path, "\#{width}x\#{height}", crop: :center)
          |> Image.write!(dest_path)
          {:ok, %{content_type: "image/webp"}}
        end
      end
  """

  @doc """
  Returns true if this variant can handle the given content type.
  """
  @callback accept?(content_type :: String.t()) :: boolean()

  @doc """
  Transform a file and write the result.

  Reads the file at `source_path`, applies the transformation, and writes the
  result to `dest_path`. Returns `{:ok, metadata}` where metadata is a map
  that can include:

  - `:content_type` - the media type of the output file, `type/subtype`;
    stored as it is compared, lower-cased and without parameters. By
    default the source's content type
  - `:filename` - the variant blob's filename, a non-empty string without
    `/`, `\\` or control characters. By default `<variant>_<filename>`, the
    variant's name and the source's filename

  A `:content_type` or `:filename` that breaks these rules fails the
  generation, as `{:error, reason}` does; `nil` counts as not returned. Any
  other keys are stored, with string keys, in the variant blob's `analysis`
  under `"transform"`.

  A variant module defines `transform/3` or `transform/4`. Where it defines
  `transform/4`, that one is called. A host that declares a variant module
  with neither gets a compile warning, and its generation fails.
  """
  @callback transform(
              source_path :: String.t(),
              dest_path :: String.t(),
              opts :: keyword()
            ) :: {:ok, map()} | {:error, term()}

  @typedoc """
  What `transform/4` is told of the source blob.
  """
  @type source :: %{
          filename: String.t() | nil,
          content_type: String.t() | nil,
          byte_size: non_neg_integer() | nil,
          metadata: map() | nil,
          analysis: map() | nil
        }

  @doc """
  Transform a file, knowing the source blob. As `transform/3`, with
  `source`, which holds the source blob's `:filename`, `:content_type`,
  `:byte_size`, `:metadata` and `:analysis` as they are when the variant is
  generated.

  `:metadata` is the map given when the file was attached. `:analysis`
  holds the results of the analyzers that have run by then, under each
  analyzer's name; one that has not run has no entry:

  - a `generate: :eager` variant is generated in the attach after its eager
    analyzers ran: their results are there, and those of `analyze: :oban`
    analyzers are not, since their jobs run after the attach;
  - a `generate: :oban` variant's job and the analyzers' job run in no set
    order: the eager analyzers' results are there, and an `analyze: :oban`
    analyzer's only if its job ran first;
  - a variant generated on demand, by the first request to its URL, or by
    `AshStorage.Operations.ensure_variant/4`, sees whatever has run by
    then: the eager analyzers' results, and those `analyze: :oban` jobs
    that have finished.

  A variant generated again later, after a failure or a change of its
  definition, sees the analysis as it is then.
  """
  @callback transform(
              source_path :: String.t(),
              dest_path :: String.t(),
              opts :: keyword(),
              source :: source()
            ) :: {:ok, map()} | {:error, term()}

  @optional_callbacks transform: 3, transform: 4
end
