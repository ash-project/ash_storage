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

  `use AshStorage.Service` sets the behaviour, and is what 1.x supports. A
  service that sets only `@behaviour AshStorage.Service` compiles and runs
  today, and nothing checks for it, but a later 1.x version may add an
  optional callback whose default only `use` gives; such a service would
  then miss it.

  `AshStorage.Service.Conformance` is a test suite that checks a service
  against the rules of this module.

  ## Capabilities

  `c:capabilities/1` lists what may be done with the service as the context
  configures it. What it does not list is refused:

  - `:direct_upload` - `c:direct_upload/3` may be called, so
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
  - `:range` - `c:stream/3` honours the `:range` option. Without it the
    option is never passed, and `AshStorage.Operations.stream_download/2`
    with `:range` returns
    `{:error, %AshStorage.Error.Unsupported{capability: :range}}`.
  - `:url` - `c:url/3` may be called: the URL calculations,
    `AshStorage.Operations.blob_url/2` and `AshStorage.Plug.Blobs` with
    `:redirect` hand out the service's URLs. Without it an attachment's URL
    calculations return URLs served through the application when the blob
    resource has a `base_url`, and fail with
    `%AshStorage.Error.Unsupported{capability: :url}` when it has none; a
    variant's URL calculations fail with it either way, and a redirect of
    `Plug.Blobs` is `502`.
  - `:url_disposition` - the response to the service's URL carries the
    disposition, filename and content type of the
    `AshStorage.Service.UrlOptions` it was made with;
    `AshStorage.Service.UrlOptions.content_disposition/1` gives the header
    as `AshStorage.Plug.Blobs` sends it. Without it
    `AshStorage.Plug.Blobs` answers `502` when a redirect has to force a
    download, since the file could render in the browser, and
    `AshStorage.Operations.blob_url/2` refuses a `:disposition`.

  A name outside this list raises `ArgumentError` where the library reads
  the capabilities, and `AshStorage.Services.validate!/1` reports it. The
  callback is called before each use that depends on a capability, so keep
  it pure and cheap.

  ## What a service keeps per blob

  `c:upload/3` can return a state for the blob: a map with string keys and
  JSON values, which the library writes on the blob's row when the blob is
  stored and does not look inside. Every later call for that blob gets it
  back as `ctx.state`: `c:stream/3`, `c:head/2`, `c:delete/2`, `c:url/3`.
  A service that wraps another one keeps the inner service's state inside
  the state it returns and hands it on, as `AshStorage.Service.Mirror` does
  for its children; `AshStorage.Services.child/2` gives the inner context.

  ## Keys

  The key of a new file has passed `AshStorage.Key.validate/1` before `upload/3`
  or `direct_upload/3` is called. A service must still not trust the keys it
  is given. Reads and deletes pass the key stored on the blob record, which may
  be older than those rules, and the serving plugs pass keys taken from
  request paths after a looser check. Keep your own containment, as
  `AshStorage.Service.Disk` does for its root.

  ## Errors

  A callback that fails returns `{:error, error}` with one of the exceptions
  listed in `AshStorage.Error`, chosen by what went wrong:

  - `AshStorage.Error.NotFound` - no file under the key, from `stream/3`
    or `head/2`. `delete/2` returns `:ok` instead.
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
  with `404` by `AshStorage.Plug.Blobs`, and `AshStorage.Service.Mirror`
  reads the next service) and treats every other error as a failure. Put no
  option values, credentials, request headers or response bodies into an
  error.
  """

  alias AshStorage.Service.Context

  @type key :: String.t()

  @typedoc "What `c:head/2` reports about a stored object."
  @type head :: %{
          required(:byte_size) => non_neg_integer() | nil,
          required(:checksum) => {:md5 | :sha256, String.t()} | nil,
          required(:content_type) => String.t() | nil,
          optional(:mismatch) => {atom(), term(), term()}
        }
  @type capability ::
          :direct_upload
          | :logical_checksum
          | :range
          | :url
          | :url_disposition

  @typedoc """
  An option of `c:stream/3`. `:range` is `{first, last}` in bytes, both
  included, with `last` `nil` to read to the end.
  """
  @type stream_option :: {:range, {non_neg_integer(), non_neg_integer() | nil}}

  @capabilities [
    :direct_upload,
    :logical_checksum,
    :range,
    :url,
    :url_disposition
  ]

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
  Read a file's bytes.

  Returns `{:ok, enumerable}`: binaries which, concatenated, are the bytes
  stored under `key`, read as the enumerable is consumed. An error known
  before the first byte is returned: a key that holds nothing is
  `AshStorage.Error.NotFound`, never an empty enumerable. An error in the
  middle of the read is raised, as one of the exceptions of
  `AshStorage.Error`.

  Return the bytes as they were stored, whatever the object's content type:
  services built on `Req` (S3, AzureBlob) turn off its `decode_body` step.

  Options:

  - `:range` - `{first, last}`: only the bytes from `first` to `last`,
    both included, counted from 0; `last` `nil` reads to the end. Bytes
    past the end of the file are not there: a range that starts past it
    reads nothing. Passed only to a service that grants `:range`.

  The library reads a whole file through `AshStorage.Operations.download/2`,
  which verifies the bytes against the blob's checksum; a service does not
  verify what it reads.
  """
  @callback stream(key(), Context.t(), [stream_option()]) ::
              {:ok, Enumerable.t()} | {:error, AshStorage.Error.t()}

  @doc """
  Delete a file from the storage service.

  Return `:ok` for a key that holds no file, as the built-in services do:
  the library deletes a key whose upload may have failed part way, and
  purges variant rows that were never generated.
  """
  @callback delete(key(), Context.t()) :: :ok | {:error, AshStorage.Error.t()}

  @doc """
  A URL a client can fetch the file from.

  Needed, and called, only when `c:capabilities/1` grants `:url`. The
  options say what the response should carry (see
  `AshStorage.Service.UrlOptions`); a service that grants
  `:url_disposition` makes the response carry them, and one that does not
  ignores them. Return `{:ok, url}`, or an error: missing credentials are
  `AshStorage.Error.Invalid`, not a raise.
  """
  @callback url(key(), Context.t(), AshStorage.Service.UrlOptions.t()) ::
              {:ok, String.t()} | {:error, AshStorage.Error.t()}

  @doc """
  Where a client uploads the file of `key` directly: a signed URL or form.

  Needed, and called, only when `c:capabilities/1` grants `:direct_upload`.

  Receives what the client declared as an `AshStorage.DirectUpload.Request`,
  with every field set but a checksum that was not declared, and returns
  `{:ok, %AshStorage.DirectUpload.Target{}}`: the URL, the method, the
  headers of a signed `PUT` (such as an S3 presigned URL or an Azure SAS
  URL) or the fields of a signed form, when the target stops accepting the
  upload, and the algorithm of the declared checksum when the upload will
  be verified against it. Return that algorithm only for a checksum that
  will be verified: `AshStorage.Operations.prepare_direct_upload/3`
  refuses a declared checksum the target does not name. It copies the
  target into the `AshStorage.DirectUpload` it returns. Any other result
  fails the call with `{:error, %ArgumentError{}}`. The blob row is written
  only after the service has returned a target, so an error leaves none.
  """
  @callback direct_upload(key(), Context.t(), AshStorage.DirectUpload.Request.t()) ::
              {:ok, AshStorage.DirectUpload.Target.t()} | {:error, AshStorage.Error.t()}

  @doc """
  What the service knows about a stored object, without its body.

  Returns `{:ok, head}`:

  - `:byte_size` - the object's size, or `nil` when the service cannot tell:
    the number of bytes `c:stream/3` yields for it
  - `:checksum` - the checksum of the whole object the service holds, as
    `{:sha256, base64}` or `{:md5, base64}`, or `nil` when it has none
  - `:content_type` - the content type the object was stored with, or `nil`
  - `:mismatch` - optional: `{reason, expected, actual}` when the object is
    not of the kind the service's upload targets store, such as an Azure
    blob that is not a block blob or that a copy created; `reason` is an atom that names what
    differs

  A missing key is `AshStorage.Error.NotFound`. The library confirms a
  direct upload with it before the blob is attached, and refuses the upload
  when the size or the content type is not the declared one, when the size
  is over the attachment's limit, when the checksum is not the declared
  one, and when `:mismatch` is set.
  """
  @callback head(key(), Context.t()) ::
              {:ok, head()} | {:error, AshStorage.Error.t()}

  @doc """
  Checks the options the service is defined with.

  Optional. `AshStorage.Services.validate!/1` calls it for each service of a
  blob resource, so that a wrong option fails the boot and not the first
  upload, and the compiler calls it for each service defined in a
  `services` section, where a problem is a compile warning. It is not
  called when a service is used: an option that is wrong then is an error
  of the callback that reads it. Nor is it called for a definition that is
  not a `{module, options}` tuple with a keyword list, or whose module
  cannot be loaded.

  `context` is the one `c:capabilities/1` gets there: `:service` is the
  name, `:blob_resource` the blob resource, and `:service_opts` the
  options without `:tenant_opts`. There is no blob, actor or tenant.

  `definitions` holds every service the blob resource declares, this one
  included, by name: `{module, options}` as it is written, with
  `:tenant_opts` where it has them, or `nil` for one without a definition,
  or with one that is not well formed. At the boot these are the
  definitions in effect, where the configuration wins over the section.
  The compiler knows the section only, so there `nil` can be a service the
  configuration defines. Options that come from the tenant are not known in
  either place: look for `:tenant_opts` in this service's entry of
  `definitions` before calling an option missing.

  Return `:ok`, or `{:error, message}` or `{:error, messages}`, a list that
  is not empty. A message goes on after the service's name, as in
  `{:error, "needs a :bucket"}`, which the boot reports as
  `MyApp.Storage.Blob: :primary needs a :bucket`. Put no option value in
  one: it ends in the boot's error or the compiler's output, and the other
  services' options in `definitions` can hold credentials.

  Call no service and open no connection. A callback that raises, exits,
  throws or returns something else is reported as a problem of the
  service, by what it did and, for an exception, by the exception's name;
  its message is left out, since it can show an option.
  """
  @callback validate_options(
              Context.t(),
              definitions :: %{atom() => {module(), keyword()} | nil}
            ) :: :ok | {:error, String.t() | [String.t(), ...]}

  @optional_callbacks direct_upload: 3, url: 3, validate_options: 2
end
