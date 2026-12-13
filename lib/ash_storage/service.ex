defmodule AshStorage.Service do
  @moduledoc """
  Behaviour for storage service backends.

  A service provides a uniform interface for storing, retrieving, and managing files
  regardless of the underlying storage technology (local disk, S3, GCS, Azure, etc.).

  All callbacks receive an `%AshStorage.Service.Context{}` struct which contains
  the service-specific options as well as broader context (resource, attachment,
  actor, tenant).

  ## Implementing a Service

  To implement a custom storage service, define a module that uses this
  module:

      defmodule MyApp.Storage.CustomService do
        use AshStorage.Service

        @impl true
        def capabilities(_context), do: []

        @impl true
        def upload(key, source, context) do
          bucket = context.service_opts[:bucket]
          # Upload implementation
        end

        # ... implement the other callbacks
      end

  `use AshStorage.Service` sets the behaviour. Use it rather than
  `@behaviour AshStorage.Service`: a later version can give an optional
  callback a default through it without breaking your service.

  ## Capabilities

  `c:capabilities/1` lists what may be done with the service as the context
  configures it. What it does not list is refused:

  - `:direct_upload` - `c:direct_upload/2` may be called, so
    `AshStorage.Operations.prepare_direct_upload/3` works for attachments
    on the service. Without it that call returns
    `{:error, %AshStorage.Error.Unsupported{capability: :direct_upload}}`
    before any blob is created.
  - `:logical_checksum` - the library stores the SHA-256 of the bytes it
    uploads as the blob's checksum, and verifies a download against it.
    Without it the blob's row holds no checksum: not after an upload, not
    after the confirmation of a direct upload, not for the blob's variants,
    and its downloads are not verified by the library. The source a
    service's `c:upload/3` gets carries the SHA-256 either way. A service
    that changes the bytes it stores, such as one that encrypts them, grants
    it only if it gives back the bytes it was given.

  A name outside this list raises `ArgumentError` where the library reads
  the capabilities, and `AshStorage.Services.validate!/1` reports it. The
  callback is called before each use that depends on a capability, so keep
  it pure and cheap.

  ## What a service keeps per blob

  `c:upload/3` can return a state for the blob: a map with string keys and
  JSON values, which the library writes on the blob's row when the blob is
  stored and does not look inside. Every later call for that blob gets it
  back as `ctx.state`: `c:download/2`, `c:head/2`, `c:delete/2`, `c:url/2`.
  A service that wraps another one keeps the inner service's state inside
  the state it returns and hands it on, as `AshStorage.Service.Mirror` does
  for its children; `AshStorage.Services.child/2` gives the inner context.

  ## Keys

  The key of a new file has passed `AshStorage.Key.validate/1` before `upload/3`
  or `direct_upload/2` is called. A service must still not trust the keys it
  is given. Reads and deletes pass the key stored on the blob record, which may
  be older than those rules, and the serving plugs pass keys taken from
  request paths after a looser check. Keep your own containment, as
  `AshStorage.Service.Disk` does for its root.

  ## Errors

  A callback that fails returns `{:error, error}` with one of the exceptions
  listed in `AshStorage.Error`, chosen by what went wrong:

  - `AshStorage.Error.NotFound` - no file under the key, from a read or
    `head/2`. `delete/2` returns `:ok` instead.
  - `AshStorage.Error.Denied` - the service refused the credentials or the
    signature.
  - `AshStorage.Error.Unavailable` - the service could not be reached, or
    failed; the same call may succeed later.
  - `AshStorage.Error.Invalid` - the call cannot succeed as made: a key or an
    option the service rejects, credentials that cannot be found.
  - `AshStorage.Error.ChecksumMismatch` - the bytes do not match the
    checksum sent with them or expected of them.
  - `AshStorage.Error.Unsupported` - the service cannot do what was asked.

  The library acts on `AshStorage.Error.NotFound` (a missing file is answered
  with `404` by `AshStorage.Plug.Proxy`, and `AshStorage.Service.Mirror`
  reads the next service) and treats every other error as a failure. Put no
  option values, credentials, request headers or response bodies into an
  error.
  """

  alias AshStorage.Service.Context

  @type key :: String.t()

  @typedoc "What `c:head/2` reports about a stored object."
  @type head :: %{
          byte_size: non_neg_integer() | nil,
          checksum: {:md5 | :sha256, String.t()} | nil,
          content_type: String.t() | nil
        }
  @type capability :: :direct_upload | :logical_checksum

  @capabilities [:direct_upload, :logical_checksum]

  @doc false
  defmacro __using__(_opts) do
    quote do
      @behaviour AshStorage.Service
    end
  end

  @doc false
  @spec known_capabilities() :: [capability()]
  def known_capabilities, do: @capabilities

  @doc """
  What may be done with the service as `context` configures it. See
  "Capabilities" above.
  """
  @callback capabilities(Context.t()) :: [capability()]

  @doc """
  Store the source's bytes under `key`.

  Read the bytes with `AshStorage.Service.Source.stream/1` or
  `AshStorage.Service.Source.binary/1`. The source also carries their size,
  their SHA-256, and the filename and content type when known, so a service
  can record them on the object (the bundled S3 service sends
  `Content-Type`).

  Verify the bytes on their way in with the algorithm the service supports:
  the source's SHA-256, or the MD5 that
  `AshStorage.Service.Source.checksum/2` computes. When what was stored does
  not match, store nothing and return `AshStorage.Error.ChecksumMismatch`.
  The bundled services do: S3 sends `x-amz-checksum-sha256`, Azure
  `Content-MD5`, and Disk and the test service compare the SHA-256 of what
  they wrote.

  Return `{:ok, %{}}`, or `{:ok, %{state: map}}` to keep a state for the
  blob (see "What a service keeps per blob" above). Any other key in the
  result, or another shape, a bare `:ok` included, fails the upload with
  `{:error, %ArgumentError{}}`, and the file and the blob's row are removed
  as after any failed upload: a service cannot set the blob's attributes.
  """
  @callback upload(key(), AshStorage.Service.Source.t(), Context.t()) ::
              {:ok, %{optional(:state) => map()}} | {:error, AshStorage.Error.t()}

  @doc """
  Download a file from the storage service.

  Returns the file contents as raw bytes, regardless of the stored object's
  `content-type`. Callers writing the result to disk or piping it to a client
  get back the exact bytes that were uploaded.

  Services built on `Req` (S3, AzureBlob) disable Req's default `decode_body`
  step to honor this contract — otherwise a `text/csv` object would come back
  as parsed rows and `application/json` as an Elixir map. Services may expose
  a `:decode_body` service option to opt back into content-type decoding when
  that is what the caller wants.
  """
  @callback download(key(), Context.t()) ::
              {:ok, binary()} | {:error, AshStorage.Error.t()}

  @doc """
  Stream a file's bytes from the storage service.

  Returns an enumerable of binary chunks which, concatenated, are exactly the
  bytes `download/2` would return. Lets callers forward large objects to a
  client without holding the whole body in memory.

  This callback is optional. Call
  `AshStorage.Operations.stream_download_from_service/3` rather than invoking it
  directly — services that don't implement it fall back to `download/2` there
  and yield the body as a single chunk.

  A stream is not verified: the body cannot be hashed before the caller has
  seen part of it. `AshStorage.Operations.download/2` verifies what it reads
  against the blob's checksum.

  `{:ok, enumerable}` means the object was confirmed to exist at call time, not
  that every chunk is guaranteed to arrive — enumeration can still raise if the
  object is removed mid-stream. Callers that have already begun writing a
  response should be prepared for that.
  """
  @callback stream_download(key(), Context.t()) ::
              {:ok, Enumerable.t()} | {:error, AshStorage.Error.t()}

  @doc """
  Delete a file from the storage service.

  Return `:ok` for a key that holds no file, as the built-in services do:
  the library deletes a key whose upload may have failed part way, and
  purges variant rows that were never generated.
  """
  @callback delete(key(), Context.t()) :: :ok | {:error, AshStorage.Error.t()}

  @doc """
  Generate a URL for accessing a file.

  Service-specific options like `:expires_in`, `:disposition`, `:filename`,
  and `:content_type` can be passed via the context's service_opts.
  """
  @callback url(key(), Context.t()) :: String.t()

  @doc """
  Generate a signed URL or form for direct client-side upload.

  Needed, and called, only when `c:capabilities/1` grants `:direct_upload`.

  Returns a map with at minimum a `:url` key. Depending on the service,
  it may also include `:headers` (for signed PUT URLs such as S3 presigned
  URLs or Azure SAS URLs) or `:fields` (for S3 presigned POST/form uploads).

  `AshStorage.Operations.prepare_direct_upload/3` reads these keys into an
  `AshStorage.DirectUpload`, and ignores any other:

  - `:url` - (required) where the client uploads the file
  - `:method` - `:put` or `:post` (default: `:put`)
  - `:headers` - a map, or a list of `{name, value}` pairs (default: none)
  - `:fields` - the form fields of a `:post` upload, a map or a list of
    `{name, value}` pairs (default: none)
  - `:expires_at` - a `DateTime`, when the target stops accepting the upload
    (default: `nil`, not reported)
  """
  @callback direct_upload(key(), Context.t()) ::
              {:ok, map()} | {:error, AshStorage.Error.t()}

  @doc """
  What the service knows about a stored object, without its body.

  Returns `{:ok, head}`:

  - `:byte_size` - the object's size, or `nil` when the service cannot tell
  - `:checksum` - the checksum of the whole object the service holds, as
    `{:sha256, base64}` or `{:md5, base64}`, or `nil` when it has none
  - `:content_type` - the content type the object was stored with, or `nil`

  A missing key is `AshStorage.Error.NotFound`. The library confirms a
  direct upload with it before the blob is attached.
  """
  @callback head(key(), Context.t()) ::
              {:ok, head()} | {:error, AshStorage.Error.t()}

  @optional_callbacks direct_upload: 2, stream_download: 2
end
