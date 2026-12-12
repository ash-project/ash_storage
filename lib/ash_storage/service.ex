defmodule AshStorage.Service do
  @moduledoc """
  Behaviour for storage service backends.

  A service provides a uniform interface for storing, retrieving, and managing files
  regardless of the underlying storage technology (local disk, S3, GCS, Azure, etc.).

  All callbacks receive an `%AshStorage.Service.Context{}` struct which contains
  the service-specific options as well as broader context (resource, attachment,
  actor, tenant).

  ## Implementing a Service

  To implement a custom storage service, define a module that adopts this behaviour:

      defmodule MyApp.Storage.CustomService do
        @behaviour AshStorage.Service

        @impl true
        def upload(key, data, context) do
          bucket = context.service_opts[:bucket]
          # Upload implementation
        end

        # ... implement all callbacks
      end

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

  @doc """
  Upload a file to the storage service.

  May return `:ok` or `{:ok, extra_blob_attrs}`. When a map is returned, its entries
  are merged into the blob record on creation. This allows wrapping services (e.g.
  encryption) to store per-file metadata such as encryption keys on the blob.
  They may name only the attributes a new blob takes; anything else fails the
  attach. A `:checksum` is a base64 MD5, bare or as `"md5:<base64>"`, or
  `"sha256:<base64>"`; it is stored tagged with its algorithm.

  The Context carries the upload's `:content_type` and `:filename` when set
  by the caller of `attach/4`, so services can record them on the underlying
  object (e.g. the bundled S3 service forwards `:content_type` as the
  `Content-Type` header on PUT). See `AshStorage.Service.Context` for the
  full list of fields.
  """
  @callback upload(key(), iodata() | File.Stream.t(), Context.t()) ::
              :ok | {:ok, map()} | {:error, AshStorage.Error.t()}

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

  The context's `:expected_md5` is not honored: a service handing out chunks
  cannot hash the body before the caller has seen part of it. Use `download/2`
  when the integrity check matters.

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
  Check if a file exists in the storage service.
  """
  @callback exists?(key(), Context.t()) :: {:ok, boolean()} | {:error, AshStorage.Error.t()}

  @doc """
  Generate a URL for accessing a file.

  Service-specific options like `:expires_in`, `:disposition`, `:filename`,
  and `:content_type` can be passed via the context's service_opts.
  """
  @callback url(key(), Context.t()) :: String.t()

  @doc """
  Upload multiple files to the storage service in bulk.

  Receives a list of `{key, data}` tuples. Services that support bulk/multipart
  uploads can override this for efficiency.
  """
  @callback upload_many([{key(), iodata() | File.Stream.t()}], Context.t()) ::
              :ok | {:error, AshStorage.Error.t()}

  @doc """
  Delete multiple files from the storage service in bulk.

  Services that support bulk deletes can override this for efficiency.
  """
  @callback delete_many([key()], Context.t()) :: :ok | {:error, AshStorage.Error.t()}

  @doc """
  Generate a signed URL or form for direct client-side upload.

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
  Read integrity metadata for a stored object without downloading its body.

  Returns `{:ok, info}` with whichever of `:etag`, `:content_md5`, and
  `:byte_size` the service can provide; values the service cannot determine
  are `nil`. Used by `AshStorage.Changes.AttachBlob` to confirm direct
  uploads before linking.

  Services that don't implement this callback skip auto-confirmation; the
  framework logs a warning once per such service module so the gap is visible.
  """
  @callback head(key(), Context.t()) ::
              {:ok,
               %{
                 etag: String.t() | nil,
                 content_md5: String.t() | nil,
                 byte_size: non_neg_integer() | nil
               }}
              | {:error, AshStorage.Error.t()}

  @doc """
  Return the fields from the service opts that should be persisted on the blob
  record for later operations (e.g. async purge).

  Returns a keyword list suitable as the `fields` constraint for `Ash.Type.Keyword`.

  Example:

      def service_opts_fields do
        [
          root: [type: :string],
          bucket: [type: :string],
          region: [type: :string]
        ]
      end

  Services that don't implement this callback cannot be used with async purge.
  """
  @callback service_opts_fields() :: keyword()

  @optional_callbacks upload_many: 2,
                      delete_many: 2,
                      direct_upload: 2,
                      service_opts_fields: 0,
                      head: 2,
                      stream_download: 2
end
