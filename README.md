# AshStorage

[![CI](https://github.com/ash-project/ash_storage/actions/workflows/elixir.yml/badge.svg)](https://github.com/ash-project/ash_storage/actions/workflows/elixir.yml)
[![Hex version](https://img.shields.io/hexpm/v/ash_storage.svg)](https://hex.pm/packages/ash_storage)

An [Ash](https://hexdocs.pm/ash) extension for file storage and attachments.

## Installation

Add `ash_storage` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:ash_storage, "~> 0.1.0"}
  ]
end
```

## Setup

The [Database](documentation/topics/database.md) guide lists the tables these
resources make, their deletion rules and the indexes to add.

AshStorage requires three resources: a **blob** resource to store file metadata, an **attachment** resource to link blobs to records, and one or more **host** resources that declare attachments.

### 1. Blob resource

Every option of the blob resource is in the [`AshStorage.BlobResource` DSL reference](documentation/dsls/DSL-AshStorage.BlobResource.md).

```elixir
defmodule MyApp.StorageBlob do
  use Ash.Resource,
    domain: MyApp.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage.BlobResource],
    otp_app: :my_app

  postgres do
    table "storage_blobs"
    repo MyApp.Repo
  end

  blob do
  end

  services do
    service :local, {AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}
  end

  attributes do
    uuid_primary_key :id
  end
end
```

### 2. Attachment resource

Every option of the attachment resource is in the [`AshStorage.AttachmentResource` DSL reference](documentation/dsls/DSL-AshStorage.AttachmentResource.md).

For a single-parent use case with proper foreign keys:

```elixir
defmodule MyApp.StorageAttachment do
  use Ash.Resource,
    domain: MyApp.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage.AttachmentResource]

  postgres do
    table "storage_attachments"
    repo MyApp.Repo
  end

  attachment do
    blob_resource MyApp.StorageBlob
    belongs_to_resource :post, MyApp.Post
  end

  attributes do
    uuid_primary_key :id
  end
end
```

For attachments shared across multiple resource types, declare multiple `belongs_to_resource` entries (foreign keys will be nullable):

```elixir
attachment do
  blob_resource MyApp.StorageBlob
  belongs_to_resource :post, MyApp.Post
  belongs_to_resource :comment, MyApp.Comment
end
```

For fully polymorphic attachments (using `record_type`/`record_id` string columns instead of foreign keys), list each host with `host` instead of `belongs_to_resource`. The first argument is the value stored in `record_type` for that host's rows; a host that is not listed does not compile:

```elixir
attachment do
  blob_resource MyApp.StorageBlob
  host "post", MyApp.Post
  host "comment", MyApp.Comment
end
```

### 3. Host resource

Every option of the `storage` section is in the [`AshStorage` DSL reference](documentation/dsls/DSL-AshStorage.md).

```elixir
defmodule MyApp.Post do
  use Ash.Resource,
    domain: MyApp.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage]

  storage do
    service :local
    attachment_resource MyApp.StorageAttachment

    has_one_attached :cover_image
    has_many_attached :documents
  end

  # ...
end
```

A host resource needs a single primary key attribute: attachments refer to their record
by it, whatever its name.

This automatically adds:

- `has_one :cover_image` / `has_many :documents` relationships to load attachments
- A `cover_image_url` calculation for each `has_one_attached`, `documents_urls`
  for each `has_many_attached`, and one per variant (`cover_image_thumbnail_url`)
- `attach_cover_image`, `detach_cover_image` and `purge_cover_image` update
  actions
- A `url` calculation on each attachment record

These names are reserved: a host that declares one of them itself does not
compile. The blob and attachment resources get the actions the library calls
itself, such as `:read_blobs` and `:create_attachment`, none of them primary,
and a primary `:read` when they declare none.

### Policies and multitenancy

A file operation is authorized at the host resource's action, such as
`attach_cover_image`. What AshStorage does after that, on blob and attachment
rows and in background jobs, carries the caller's actor and tenant and a
private marker that `AshStorage.Checks.AshStorageInteraction` matches. To let
only the library change those rows, give the blob and attachment resources a
bypass:

```elixir
policies do
  bypass AshStorage.Checks.AshStorageInteraction do
    authorize_if always()
  end
end
```

See [Authorization and multitenancy](documentation/topics/authorization.md) for
read policies, direct uploads, background jobs and tenants.

## Usage

### Attaching files

```elixir
{:ok, %{blob: blob}} =
  AshStorage.Operations.attach(post, :cover_image, file_data,
    filename: "photo.jpg",
    content_type: "image/jpeg"
  )
```

For `has_one_attached`, attaching replaces any existing attachment (the old file is purged). For `has_many_attached`, each attach appends.

### Loading attachments

```elixir
post = Ash.load!(post, :cover_image)
post.cover_image.blob.filename
#=> "photo.jpg"

post = Ash.load!(post, :cover_image_url)
post.cover_image_url
#=> "/storage/a81bf21e2442..."

post = Ash.load!(post, documents: :blob)
Enum.map(post.documents, & &1.blob.filename)
#=> ["report.pdf", "notes.txt"]

# Load URLs via the attachment's url calculation
post = Ash.load!(post, documents: [:url])
Enum.map(post.documents, & &1.url)
#=> ["/storage/a81bf21e2442...", "/storage/f9c3e71d8810..."]
```

### Detaching and purging

```elixir
# Detach (remove link, keep file)
AshStorage.Operations.detach(post, :cover_image)

# Purge (remove link, blob record, and file)
AshStorage.Operations.purge(post, :cover_image)

# For has_many_attached, specify which blob
AshStorage.Operations.detach(post, :documents, blob_id: blob.id)
AshStorage.Operations.purge(post, :documents, blob_id: blob.id)

# Purge all documents
AshStorage.Operations.purge(post, :documents, all: true)
```

Purging removes the blob's variants along with it. A blob that another attachment row
still references is kept, with its file, until the last of them is purged.

A detached blob is kept with its file for the blob resource's grace period (48 hours by
default), and then `AshStorage.Operations.sweep/2` purges it if no attachment row references it
again; see [Purging and cleanup](documentation/topics/purging-and-cleanup.md).

### Dependent destroy

Control what happens to attachments when a record is destroyed:

```elixir
storage do
  has_one_attached :cover_image                    # default: dependent: :purge
  has_many_attached :documents, dependent: :detach # keep files, remove links
  has_many_attached :logs, dependent: false         # do nothing
end
```

With `dependent: :purge` or `:detach`, the record's attachment rows are removed before the record
is deleted, in the same transaction. A destroy then works whatever the attachment's foreign key
to its owner says, and a destroy that fails keeps the rows. With `dependent: false` AshStorage
does nothing, and that foreign key decides; the [Database](documentation/topics/database.md#deletion-rules)
guide lists what each rule does, with the other foreign keys between the tables.

File deletion happens outside the database transaction, and only once the destroy succeeded, so a
failed file delete won't roll back the record destroy.
Purging also removes the blob's variants, and keeps a blob that another record still references.
On a data layer without transactions, such as ETS, a destroy that fails after the attachments were
removed leaves the record without them.

Soft destroy actions (where `action.soft?` is true) skip dependent attachment handling entirely.

## Configuring the storage service

Services are declared, with a name, on the blob resource, and a host names
the one it uses. See the [Services](documentation/topics/services.md) guide
and `AshStorage.Services`.

### Declaring services (DSL)

```elixir
defmodule MyApp.StorageBlob do
  # ...
  services do
    service :local, {AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}
    service :avatars, {AshStorage.Service.S3, bucket: "avatars"}
  end
end
```

### Naming a service on the host

```elixir
storage do
  service :local
  attachment_resource MyApp.StorageAttachment

  # an attachment can name another service of the blob resource
  has_one_attached :avatar, service: :avatars
end
```

A name the blob resource does not declare is reported when the host compiles.

### Per-environment (application config)

A name may be declared without a definition and defined in configuration,
which is read each time the service is used, so `config/runtime.exs` works.
A definition in configuration replaces the one in the DSL. This requires
`otp_app` on the blob resource:

```elixir
services do
  service :local, {AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}
  service :avatars
end
```

```elixir
# config/runtime.exs
config :my_app, MyApp.StorageBlob,
  services: [
    avatars: {AshStorage.Service.S3, bucket: "prod-avatars", region: "eu-west-1"}
  ]
```

Call `AshStorage.Services.validate!/1` when your application starts to find a
name without a definition, or a definition that is not `{module, options}`,
before the first upload does.

### Switching to a test service

`AshStorage.Service.Test` is an in-memory service for tests. Define your
services as it in your test config:

```elixir
# config/test.exs
config :my_app, MyApp.StorageBlob,
  services: [
    local: {AshStorage.Service.Test, []},
    avatars: {AshStorage.Service.Test, []}
  ]
```

Then in your test helper or setup:

```elixir
# test/test_helper.exs
AshStorage.Service.Test.start()

# In each test
setup do
  AshStorage.Service.Test.reset!()
  :ok
end
```

## Storage services

AshStorage ships with:

- `AshStorage.Service.Disk` — Local filesystem storage. Files are written with owner-only modes (`owner_only: false` turns that off)
- `AshStorage.Service.Test` — In-memory storage for tests
- `AshStorage.Service.S3` — S3-compatible storage (requires [`req_s3`](https://hex.pm/packages/req_s3))
- `AshStorage.Service.AzureBlob` — Azure Blob Storage (requires [`req`](https://hex.pm/packages/req))
- `AshStorage.Service.Mirror` — Keeps a file in several registered services of a blob resource, for redundancy

`use AshStorage.Service` to add a custom backend, and check it with
`AshStorage.Service.Conformance`; see
[Writing a service](documentation/topics/services.md#writing-a-service).

### Public S3 and Azure URLs

Set `public_base_url` to serve files from a CDN or a custom domain, such as
CloudFront or an R2 custom domain:

```elixir
services do
  service :public,
          {AshStorage.Service.S3,
           bucket: "my-bucket",
           prefix: "uploads/",
           public_base_url: "https://cdn.example.com"}
end
```

A file with the key `photo.jpg` then gets the URL
`https://cdn.example.com/uploads/photo.jpg`. The bucket name is not added.
Presigned URLs, uploads, and downloads still use the S3 endpoint.
`AshStorage.Service.AzureBlob` takes the same option, and does not add the
container name.

### Streaming downloads

`AshStorage.Operations.download/2` returns the whole file as one binary,
verified against the blob's checksum. For large files — proxying downloads
through your own app, for instance — use
`AshStorage.Operations.stream_download/2` instead, which returns an enumerable
of binary chunks:

```elixir
{:ok, chunks} = AshStorage.Operations.stream_download(blob)

conn
|> Plug.Conn.put_resp_content_type("application/octet-stream")
|> Plug.Conn.send_chunked(200)
|> then(fn conn ->
  Enum.reduce_while(chunks, conn, fn chunk, conn ->
    case Plug.Conn.chunk(conn, chunk) do
      {:ok, conn} -> {:cont, conn}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end)
end)
```

Every service reads through `c:AshStorage.Service.stream/3`, in chunks as
the enumerable is consumed. `range: {first, last}` reads part of a file,
from a service that grants `:range`: Disk, S3, AzureBlob and Test do, and
a Mirror whose children do. No checksum verification happens on this path;
use `download/2` when the blob's `:checksum` must be verified.

### Mirroring across multiple backends

`AshStorage.Service.Mirror` keeps a file in several services of the same blob resource. It names its children: a primary and its mirrors, each a service the blob resource declares. Uploads go to the primary and then to each mirror in order; deletes go to every child; reads consult the primary first and fall through to the mirrors on `AshStorage.Error.NotFound`; `url/3` goes through the primary.

```elixir
services do
  service :primary, {AshStorage.Service.S3, bucket: "primary"}
  service :backup, {AshStorage.Service.S3, bucket: "backup", region: "eu-west-1"}
  service :durable, {AshStorage.Service.Mirror, primary: :primary, mirrors: [:backup]}
end
```

An upload is fail-fast: if a child fails, the upload stops without rolling back what earlier children stored. An attach whose upload fails then removes its blob, and that delete goes to every child, so what the earlier children stored goes with it. A delete tries every child, and one that fails leaves the blob marked for purge.

A mirrored blob's row holds the name of the Mirror, so every operation on it, a purge that starts from the row included, reaches each child service as it is configured then.

### Live service integration tests

External service integration tests are excluded from normal `mix test` runs:

```bash
mix test --include s3_integration test/ash_storage/service/s3_integration_test.exs
mix test --include azure_integration test/ash_storage/service/azure_blob_integration_test.exs
```

The S3 suite starts RustFS, an S3-compatible server, with Docker. The Azure suite starts Azurite with Docker. Disk and Test service coverage run as part of the normal test suite.

## Storage keys

Each file is stored under a key: a random one by default, prefixed with the tenant when there is
one, or whatever the attachment's `path` function returns. Keys are checked before anything is
stored. A key is made of segments separated by `/`, and a segment may contain only ASCII letters,
digits, `.`, `_` and `-`, and must not end with `.`. A key has no empty, `.` or `..` segment and
is at most 1024 bytes long. See [Storage keys](documentation/topics/storage-keys.md) for the
rules, for `path` functions and for tenant prefixes.

## Serving files

Mount a plug to serve stored files, for example for the Disk service, at the path its `base_url`
names:

```elixir
forward "/storage", AshStorage.Plug.DiskServe, root: "priv/storage", inline: :images
```

The serving plugs send `X-Content-Type-Options: nosniff` and serve every file as a download unless
its content type is allowed by the mount's `:inline` option. `AshStorage.Plug.Blobs` with
`:redirect` passes that decision to the storage service, and answers `502` when it must force a
download that the service's URL cannot carry.
With a `:secret`, a mount serves only signed URLs, such as those the Disk service builds with the
same value as its `:url_secret`. The token in the URL covers the key, the expiry and the response parameters, so a URL
holder cannot change them. Secrets can be rotated and read at runtime, and a mount can cap the
lifetime of the URLs it accepts with `max_lifetime_seconds`.
See [Serving files](documentation/topics/serving.md) for the options and for serving user content
from a separate origin.

## Roadmap

What is planned and not done yet:

- **Separate packages for S3 and Azure Blob Storage** — The S3 and Azure Blob services are to move out of this package into separate ones; their names are to be decided.
- **Orphan cleanup** — Blobs that no attachment row references are already purged after a grace period (see [Purging and cleanup](documentation/topics/purging-and-cleanup.md)). Blob rows whose file is missing, and files without a blob row, are not found yet.
- **Multipart and block uploads** — S3 multipart uploads and Azure `Put Block` / `Put Block List`, for very large files and resumable direct uploads, with their checksums verified (see `documentation/topics/checksum-verification.md`).
- **Azure Managed Identity / Azure AD** — OAuth-based requests and user delegation SAS generation, for environments that disable shared key access.
- **GCS** — A Google Cloud Storage service.

## Documentation

[What is stable in 1.x](documentation/topics/stability.md) lists what 1.x releases keep working, and what they may change.

- [HexDocs](https://hexdocs.pm/ash_storage)
- [Ash Framework](https://hexdocs.pm/ash)
