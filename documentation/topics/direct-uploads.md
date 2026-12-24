# Direct Uploads

Direct uploads let clients upload files straight to your storage backend (S3, MinIO, Azure Blob Storage, etc.) without proxying through your server. This is the recommended approach for large files — it keeps your application server out of the data path.

The flow has two steps:

1. **Prepare** — your server declares the file, gets a signed upload target
   (for example, an S3 presigned URL or an Azure SAS URL) from the service,
   creates a blob record, and returns the target and a signed blob id
2. **Attach** — the client uploads to that signed target, then includes the signed
   blob id in a normal create/update action

## Setup

Direct uploads require a storage service that can delegate client uploads via signed URLs or forms.
`AshStorage.Service.S3` supports S3 presigned URLs/forms,
`AshStorage.Service.AzureBlob` supports blob-level Azure SAS URLs, and
`AshStorage.Service.Disk` receives them in your application through
`AshStorage.Plug.DiskUpload` (see [Disk](#disk)). A service
takes direct uploads when it grants `:direct_upload` (see "Capabilities" in
`AshStorage.Service`): S3, AzureBlob with an account key, Disk with an
`:upload_url` and an `:upload_secret`, and the Test service do; AzureBlob with a
configured SAS token, Disk without them and `AshStorage.Service.Mirror`
do not, and
`AshStorage.Operations.prepare_direct_upload/3` returns
`{:error, %AshStorage.Error.Unsupported{capability: :direct_upload}}` for an
attachment on them, before any blob is created.

What each service's target holds the client to, as it receives the
upload; when the upload is attached, the size, the content type and the
checksum are compared again (see [What the attach compares](#what-the-attach-compares)):

| Service | Takes direct uploads | Size | Content type | Declared checksum | Target used again |
|---|---|---|---|---|---|
| `AshStorage.Service.S3`, `PUT` | yes | exact, signed `content-length` | signed `content-type` | MD5 as `content-md5` or SHA-256 as `x-amz-checksum-sha256`, checked by S3 | while valid; with a checksum, only with the same bytes |
| `AshStorage.Service.S3`, `POST` | yes | exact, the policy's `content-length-range` | the policy's `Content-Type` | MD5 only, compared when attached; a SHA-256 is refused | while valid |
| `AshStorage.Service.AzureBlob` | with an account key, not with a SAS token | not held; compared when attached | not held; compared when attached | MD5 only, checked by Azure as `content-md5`, which guards the transfer; a SHA-256 is refused | while valid and nothing is stored under its key |
| `AshStorage.Service.Disk` | with `:upload_url` and `:upload_secret` | exact, read by `AshStorage.Plug.DiskUpload` | not held; sent as `application/octet-stream` | SHA-256 only, checked by the plug; an MD5 is refused | while valid and nothing is stored under its key |
| `AshStorage.Service.Mirror` | no | | | | |

S3 was run against RustFS, an S3-compatible server, and not against AWS;
AzureBlob against Azurite, the Azure Storage emulator, and not against
Azure; Disk behind Bandit. On Azure the attach refuses a blob that is
not a block blob or that a copy created, as was run against Azurite; a
declared MD5 may not hold a client that means to store other bytes than
it declared: on Azurite `Put Blob From URL` stored the MD5 of the bytes
it copied and was refused at the attach, but it was not run against
Azure.

Every target takes an upload again, while it is valid, once nothing is
stored under its key: after the attach refused an upload and deleted it,
so that the client can send the right file, and after a blob was purged
once it was attached. A file sent after such a purge belongs to no blob,
and no sweep finds it; `:upload_expires_in` bounds how long a target takes one.

A Mirror takes none because a direct upload
would reach one of its children, and nothing would copy it to the others:
upload a mirrored attachment through the application with
`AshStorage.Operations.attach/4`, which writes to every child. The
sections below say more of each service. `AshStorage.Service.Test` takes
them for tests (see [In tests](#in-tests)).

Declare the service on the blob resource:

```elixir
services do
  service :uploads,
          {AshStorage.Service.S3,
           bucket: "my-app-uploads",
           region: "us-east-1",
           presigned: true}
end
```

For Azure Blob Storage:

```elixir
services do
  service :uploads,
          {AshStorage.Service.AzureBlob,
           account: "myaccount",
           container: "uploads",
           account_key_env: "AZURE_STORAGE_ACCOUNT_KEY",
           presigned: true}
end
```

and name it on the host:

```elixir
storage do
  service :uploads
  attachment_resource MyApp.StorageAttachment

  has_one_attached :cover_image
end
```

The blob resource signs the blob ids it hands out with its `signing_secret`.
Read it from your configuration with a function or an `{module, function, args}`
tuple, so that it does not end up in the compiled module:

```elixir
defmodule MyApp.StorageBlob do
  use Ash.Resource,
    domain: MyApp.Storage,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage.BlobResource]

  blob do
    signing_secret fn -> Application.fetch_env!(:my_app, :blob_signing_secret) end
  end

  # ...
end
```

Use at least 32 random bytes, for example from
`:crypto.strong_rand_bytes(32) |> Base.url_encode64()`. A list of secrets
signs with the first and verifies with all of them, for rotating the secret.

Azure browser uploads require CORS on the storage account and the `x-ms-blob-type: BlockBlob` request header. `AshStorage.Service.AzureBlob.direct_upload/3` includes that header in the headers of the target it returns, with `x-ms-blob-content-type`, the declared type, which the blob is stored with when the client sends it as given, and `content-md5` for a declared MD5, against which Azure checks the body. The SAS binds neither the size nor the type: Azure stores the bytes and the `x-ms-blob-content-type` the client sends, and the attach compares them with what was declared (see [What the attach compares](#what-the-attach-compares)). A declared SHA-256 is refused with an `Ash.Error.Changes.InvalidArgument` on `:checksum`.

The target's SAS is signed for one blob with create permission only: it takes one `Put Blob` of the whole file, while it is valid. A second upload to the same blob, uploads in blocks (`Put Block` and `Put Block List`) and setting the blob's properties are refused, so a client that uploads in blocks is not served by this target; uploads in blocks and multipart uploads are not part of direct uploads. A client that retries an upload whose response it did not get, after the blob arrived, gets 403 for the retry, while the blob is stored and the attach passes: on a 403 for a retry, attach the signed blob id before preparing the upload again. This was run against Azurite, the Azure Storage emulator, and not against Azure.

Azure terminology note: Azure SAS URLs can be handed to clients for a specific blob,
so they cover AshStorage's single-blob read and direct `Put Blob` upload flows. They
are not a perfect feature-for-feature match for S3 request presigning: this service
does not currently support block-level/per-part upload signing, resumable uploads,
or Azure AD/user-delegation SAS generation.

Azure-specific checklist:

- Create the blob container before uploads begin; the service creates blobs, not containers.
- Configure Blob service CORS for your browser origin, `PUT`/`OPTIONS`, and the request headers of the target: `x-ms-blob-type`, `x-ms-blob-content-type` and `content-md5`, and `x-ms-blob-cache-control` when the service has a `:cache_control`.
- Prefer `:account_key_env` or `:sas_token_env` over literal secrets in source. Literal `:account_key` and `:sas_token` values, set in `config/runtime.exs` for example, work as well: a blob's row holds only the name of its service, so every operation uses the definition as it is configured then.
- Direct uploads need an account key, from which the service signs a SAS for one blob. With a SAS token configured by `:sas_token` or `:sas_token_env`, the service takes no direct uploads, because the target would hand the token itself to the client, and `prepare_direct_upload/3` returns `{:error, %AshStorage.Error.Unsupported{capability: :direct_upload}}` before any blob is created. Managed identity / Azure AD user-delegation SAS support is not implemented yet.
- A static SAS token is reused for every other Azure operation. Use a container/account SAS with the needed permissions: read (`r`) for URLs/downloads/existence checks, create/write (`c`, `w`) for uploads, and delete (`d`) for purges.

Add an `attach_blob/2` change to your create or update actions. The function is imported into
every resource that uses the `AshStorage` extension; the argument defaults to the attachment's
name, so pass `argument:` when the signed blob id has its own. A signed blob id is a
string:

```elixir
actions do
  create :create do
    accept [:title]
    argument :cover_image_signed_id, :string, allow_nil?: true

    change attach_blob(:cover_image, argument: :cover_image_signed_id)
  end

  update :update do
    accept [:title]
    require_atomic? false
    argument :cover_image_signed_id, :string, allow_nil?: true

    change attach_blob(:cover_image, argument: :cover_image_signed_id)
  end
end
```

A signed blob id is a bearer token while it is valid, so consider declaring the
argument with `sensitive?: true` and filtering it from your request logs.

When `cover_image_signed_id` is `nil`, the change is skipped. For `has_one_attached`, an existing attachment is replaced (old file purged). For `has_many_attached`, it appends.

## Step 1: Prepare the upload

Call `prepare_direct_upload/3` with what the client declares of the file, to
get a signed upload URL and a blob record. It runs before there is a host record or a host action to authorize the caller,
so the code that calls it decides who may upload: check the caller first, for
example with `Ash.can?/3` against the action that will attach the blob. See
[Authorization and multitenancy](authorization.md#direct-uploads).

```elixir
{:ok, %AshStorage.DirectUpload{} = upload} =
  AshStorage.Operations.prepare_direct_upload(MyApp.Post, :cover_image,
    filename: "photo.jpg",
    content_type: "image/jpeg",
    byte_size: 1_234_567
  )
```

The size is required, in bytes, and is the exact size of the bytes the
client will send: a browser sends `Content-Length` itself, from the file,
and a script cannot set it. A file of no bytes is declared with
`byte_size: 0`. Run against RustFS, an S3-compatible server, such a file
was taken by `PUT`, and refused in a `POST` form; run against Azurite,
the Azure Storage emulator, it was taken by an Azure target. A client that changes
the file before it sends it, such as a resized image or a compressed
video, declares the size of what it sends.
In a browser the size is `file.size`; in a LiveView external upload,
`entry.client_size`. A content type that is not given is recorded as
`"application/octet-stream"`.

The declared size and content type are checked against the attachment's
`max_size` and `content_types` before the service is asked, and a refusal
is an `Ash.Error.Changes.InvalidArgument` on `:byte_size` or
`:content_type`; see [Upload rules](upload-rules.md).

The result is an `AshStorage.DirectUpload`, with:

- `:signed_blob_id` — the id the client sends to the action that attaches the
  blob, signed for `MyApp.Post`'s `:cover_image`; see
  [Signed blob ids](#signed-blob-ids)
- `:signed_blob_id_expires_at` — when that id expires
- `:url` — the signed URL to upload to (an S3 presigned URL or Azure SAS URL)
- `:method` — `:put` or `:post` depending on configuration
- `:headers` — a map of headers to include with the direct upload, when the
  service requires them
- `:fields` — a map of the form fields of an S3 presigned POST; empty for a PUT
- `:expires_at` — when the signed URL stops accepting the upload, or `nil`
  when the service does not report it; S3, Azure and the Test service
  report it

The two expiries are apart: the file has to reach storage before
`:expires_at`, and the attach has to happen before
`:signed_blob_id_expires_at`. Everything in the struct is meant for the
client, and it encodes to JSON as it is. It does not hold the blob record,
which is created but not yet attached to anything.

`prepare_direct_upload/3` asks the service for the target with an
`AshStorage.DirectUpload.Request`, which holds what the client declared,
the attachment's size limit, and how long the target should accept the
upload: 900 seconds, or `:upload_expires_in`, which may not be longer than
the signed blob id lives. The service answers with an
`AshStorage.DirectUpload.Target`, whose fields the result copies.

A declared checksum is accepted only when the target says, in its
`:checksum_algorithm`, that the upload will be verified against it in that
algorithm; otherwise the result is an `Ash.Error.Changes.InvalidArgument` on `:checksum`. At
the bundled services:

- a declared MD5 is accepted, and compared with the MD5 the service
  reports when the upload is attached; S3 by `PUT` also signs it into the
  target, so that S3 checks the body against it;
- on Azure that is the blob's `Content-MD5` property, and the target
  names `content-md5`, which Azure checks the body against when the
  client sends it. There a declared MD5 guards the transfer. The target's
  SAS refuses uploads in blocks, and the attach refuses a blob that is not
  a block blob or that a copy created, whose property its creator sets:
  run against Azurite, a page blob, an append blob and a copy of a blob
  whose property was set to the declared MD5 were created with the
  target's SAS, and refused at the attach. A declared MD5 may not hold a
  client that means to store other bytes than it declared: on Azurite
  `Put Blob From URL` stored the MD5 of the bytes it copied and was
  refused at the attach, but it was not run against Azure;
- a declared SHA-256 is accepted by S3 by `PUT` and by the Test service,
  and refused by S3 by `POST` and by Azure.

No blob record is written until the service has returned a target. A
refusal, by an option, a rule, the key or the service, leaves none, and a
record that cannot be written returns its error and no target.

A blob that is never attached, because the client gave up, its upload
never arrived or its attach failed after the upload was confirmed, stays
until `AshStorage.Operations.sweep/2` purges it, once the blob
resource's grace period (48 hours by default) has passed. The grace period
has to outlast the signed URL and the attach that follows it, and no signed
blob id lives longer; see [Purging and cleanup](purging-and-cleanup.md).

### What an S3 target holds the client to

By default, S3 takes a presigned `PUT` URL. It is signed for the
target's `:headers`: `content-type` with the declared type,
`content-length` with the declared size, and `content-md5` or
`x-amz-checksum-sha256` for a declared checksum. The client sends them
as they are given and adds no other header that S3 signs. A request
with another type, another size, or bytes that do not match the declared
checksum is refused by S3, and nothing is stored. A browser sets
`content-length` itself, from the file it sends.

To use presigned `POST` forms instead:

```elixir
service :uploads,
        {AshStorage.Service.S3,
         bucket: "my-app-uploads",
         direct_upload_method: :post}
```

The form's policy holds the key, the declared type as `Content-Type`, and
the declared size as both ends of its `content-length-range`. A form
cannot carry a checksum that S3 verifies: a declared MD5 is compared with
the stored object when the upload is attached, and a declared SHA-256 is
refused with an `Ash.Error.Changes.InvalidArgument` on `:checksum`. Build a `FormData` with
the returned `:fields`, each as a form field, append the file last, and
`POST` it as `multipart/form-data`: do not set `Content-Type` on the
request or send the raw file as the body.

Both were run against RustFS, an S3-compatible server, and not against
AWS. A browser that sends these headers needs the bucket's CORS rules to
allow them. A service with a `:cache_control` adds it to the target: a signed
`cache-control` header of the `PUT`, which those rules must then allow too, or
a `Cache-Control` field of the form.

The target is valid for 900 seconds by default, or for
`:upload_expires_in`; a client that prepares the upload when the file is
chosen and sends it later may need a longer value.

A target can be used again while it is valid, also after the upload has
been attached. Run against RustFS: a second `PUT` to the same URL
replaces the object with other bytes of the same size and type when no
checksum was declared, and only with the same bytes when one was; a
second `POST` of the form replaces it with other bytes of the same size
and type, whether an MD5 was declared or not. The lifetime bounds this.
An application that reads a file after it is attached, to check or
process it, declares a checksum and uploads by `PUT`, or keeps
`:upload_expires_in` short.

### Disk

`AshStorage.Service.Disk` takes direct uploads when it has an
`:upload_url` and an `:upload_secret`. The client sends the file to your
application, to `AshStorage.Plug.DiskUpload` mounted at the
`:upload_url`, which writes it where and as the service writes a file:

```elixir
# the blob resource
services do
  service :local,
          {AshStorage.Service.Disk,
           root: "priv/storage",
           base_url: "/storage/files",
           upload_url: "/storage/uploads",
           upload_secret: {MyApp.Secrets, :uploads, []}}
end

# the router
forward "/storage/uploads", AshStorage.Plug.DiskUpload,
  blob_resource: MyApp.Storage.Blob,
  service: :local
```

The target is a `PUT` of the file as the body, with the target's
`:headers`: `content-type: application/octet-stream`, whatever the
declared type, which the blob's row keeps. Its URL holds a token, signed with the `:upload_secret`, that
names the key, the declared size, and a declared SHA-256. The plug takes
a body of exactly that size, and of that SHA-256 when one was declared;
it stops reading as soon as more arrives, and removes what it wrote when
the body is refused. A declared MD5 is refused with
an `Ash.Error.Changes.InvalidArgument` on `:checksum`: the attach compares the SHA-256 that
`head/2` reports. The plug's moduledoc lists its answers. The
`:upload_secret` signs uploads only. The service's URLs are signed when it
has a `:url_secret` (see [Signed URLs](serving.md#signed-urls)).

Limits:

- The body must reach the plug unread. Behind `Plug.Parsers`, a body sent
  as JSON or as a form is read by the parser, and the plug answers `415`;
  send the file as `application/octet-stream`, which a parser with
  `pass: ["*/*"]` leaves alone.
- The plug answers requests from the page's origin. An application
  that uploads across origins puts its CORS plug in front of it.
- A Disk service whose options come from the tenant (`:tenant_opts`)
  takes no direct uploads through the plug: a request has a key and no
  tenant, and the mount refuses it.
- A target takes an upload while it is valid and nothing is stored under
  its key: a key that holds a file gets `409`. An upload that failed, or
  that the attach refused and deleted, can be sent again to the same
  target while it is valid.
- A file sent to the target of a blob that was purged after it was
  attached belongs to no blob, and no sweep finds it.
  `:upload_expires_in` bounds how long a target takes one.
- The root must be on a file system with hard links: the plug links the
  file it wrote to the key, and without them every upload gets `500`.
- A request whose handler is killed, as when the server shuts down with
  an upload in flight, leaves the file beside the key,
  `<key>.upload-<random>`, and nothing removes it.
- The `:max_lifetime_seconds` option of the plug refuses a target issued
  for longer, as it does for the serving plugs' URLs.

This was run behind Bandit, with bodies sent whole and in chunks, and not
behind Cowboy.

## Step 2: Client uploads and attaches

Send the signed URL and the signed blob id to your client. The client uploads directly to storage, then includes the signed blob id in a normal create or update:

```javascript
// 1. Upload directly to storage, with the target's headers as they are
//    (a PUT target; a POST form is sent as FormData, as above)
await fetch(prepareResponse.url, {
  method: "PUT",
  body: file,
  headers: prepareResponse.headers
});

// 2. Create the record with the blob attached
await fetch("/api/posts", {
  method: "POST",
  body: JSON.stringify({
    title: "My Post",
    cover_image_signed_id: prepareResponse.signed_blob_id
  })
});
```

No separate confirm step — the blob is attached as part of the normal action.

Before the record is written, the action verifies the signed blob id, reads the
blob and asks the service what it stored (with `head/2`). An id that is not
valid here, a variant blob, a blob marked for purge, or an upload that does
not match what was declared fails the action before anything is saved.
Sending back the blob the record already has, as a form that re-submits its
current value does, changes nothing and asks the service nothing.

This happens before the action's transaction, as the upload of a file argument
does. When the action fails after it, the blob keeps what was confirmed,
analyzed and generated and stays unattached: the client can send the same
signed blob id again while it is valid.

### What the attach compares

The first attach of a direct upload holds the declared content type and
the declared size to the `content_types` and the `max_size` of the
attachment it comes to, so that an upload prepared for one attachment is
held to the rules of the one it is attached to (see
[Upload rules](upload-rules.md)); a blob refused there is kept, and its
object with it. Then it compares what the service reports with what was
declared, and the blob's row becomes stored with the size the service
reports:

- on Azure, the blob's type, which must be a block blob, as the target
  names, and not one that a copy created;
- the size, which must be the declared one, and within the attachment's
  `max_size`;
- the content type, which must be the declared one, compared as the
  rules compare it, where the service reports one: S3 and Azure do, Disk
  and the Test service do not;
- the checksum, which must be the declared one in the same algorithm; a
  service that reports no checksum in that algorithm does not match.

An upload that fails one of these is deleted from the service before the
error is returned, and its blob's row stays pending: while the target is
valid, the client can send the right file to it and attach the same
signed blob id. Once the blob resource's grace period has passed, the
sweep removes the row and whatever lies under its key. A size or a
content type that is not the declared one, and an Azure blob of another
type or that a copy created, is an `Ash.Error.Changes.InvalidArgument` on the signed id's
argument, with the message `"does not match the upload that was
prepared"` and `vars` that name what differs:

| What differs | `vars` |
| --- | --- |
| the size | `reason: :byte_size`, `expected`, `actual` |
| the content type | `reason: :content_type`, `expected`, `actual` |
| the Azure blob's type | `reason: :blob_type`, `expected: "BlockBlob"`, `actual` |
| an Azure blob that a copy created | `reason: :copy_id`, `expected: nil`, `actual` the copy's id |

A size over the attachment's limit is the error of the rule (`rule:
:max_size`), and a checksum that does not match is an
`AshStorage.Error.ChecksumMismatch`, whose `actual` is `nil` when the
service reports no checksum in the declared algorithm.

```elixir
def attach_cover_image(post, signed_id) do
  post
  |> Ash.Changeset.for_update(:update, %{cover_image_signed_id: signed_id})
  |> Ash.update()
  |> case do
    {:ok, post} ->
      {:ok, post}

    # the upload was deleted: send the right file to the same target
    {:error, %Ash.Error.Invalid{errors: [%AshStorage.Error.ChecksumMismatch{}]}} ->
      {:error, :send_again}

    {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.InvalidArgument{vars: vars}]} = error} ->
      if vars[:reason],
        do: {:error, :send_again},
        else: {:error, error}

    {:error, error} ->
      {:error, error}
  end
end
```

An upload that has not arrived is `AshStorage.Error.NotFound`, and its
blob is kept: the client can attach the same signed blob id once the
upload is there. When an object that does not match cannot be deleted,
that is logged, and the sweep deletes it when it removes the blob. Inside
a transaction the caller opened the same holds: the object is deleted and
the row stays pending.

An attach that refuses deletes whatever lies under the key when its
delete arrives, also a file sent while that attach was running. Attach a
signed blob id by one request at a time: attaches of one id that overlap
can leave an attached blob whose file is gone.

A blob that is stored already, attached to a second record, is held to
the rules of the attachment it comes to, and never deleted here. A row
written by an earlier version of the library, which recorded no declared
size, is held to the attachment's limit by the size the service reports.

## In tests

With `AshStorage.Service.Test`, nothing receives the upload. A test sends
the file with `AshStorage.Service.Test.put_direct/2`, as the client would,
and attaches the signed blob id:

```elixir
{:ok, upload} =
  AshStorage.Operations.prepare_direct_upload(MyApp.Post, :cover_image,
    filename: "photo.jpg",
    content_type: "image/jpeg",
    byte_size: byte_size(bytes)
  )

:ok = AshStorage.Service.Test.put_direct(upload, bytes)

post
|> Ash.Changeset.for_update(:update, %{cover_image_signed_id: upload.signed_blob_id})
|> Ash.update!()
```

`put_direct/2` sends the target's headers as they are, and stores the file
only if it is what was declared: it returns `{:error, :byte_size}`,
`{:error, :content_type}` or `{:error, :checksum}` for a file that is not,
`{:error, :expired}` after the target's `:expires_at`, and `{:error, :used}`
for a second file to the same target. That last is stricter than S3,
whose targets take another upload while they are valid; on Azurite, an
Azure target refuses a second upload as well. To test what a client that sends
another type gets, change the `"content-type"` header in the target's
headers before the call.

## Signed blob ids

A signed blob id is a token for attaching, signed with the blob resource's
`signing_secret`, which takes the forms of the `:secret` of a mount (see
[Secrets](serving.md#secrets)); a list rotates it. It names:

- the blob;
- the host resource, by its module name, and the attachment;
- the tenant of the call that signed it, when there is one;
- with `bind_actor?: true`, the actor of that call.

An actor can be bound when it is a record of an Ash resource whose primary key
has no `nil` or empty part, a non-empty string, or an integer; for any other,
`bind_actor?: true` is refused with an `Ash.Error.Changes.InvalidArgument` on
`:bind_actor?`.

An action with `attach_blob/2` takes an id signed for its resource and the
attachment the change names, in the same tenant, and for an id bound to an actor,
with that actor. It does not take a blob's key: a key in the argument is refused
like any id that is not valid here.

The id is not encrypted. Its claims, the blob's key among them, can be read by
whoever holds it; the key in it authorizes nothing. The id names a kind of
record, not a record, and can be used more than once while it is valid: whoever
holds it can attach the blob to every record of the host they may update, and
a record that attached it keeps the file after the record it was uploaded for
lets go of it. Hand an id only to whoever may do that. Renaming the host module
refuses the ids that are out; their holders prepare the upload again.

An id is valid for a day by default, or for the blob resource's grace period
when that is shorter. `:expires_in` sets another lifetime, up to the grace
period: no id outlives the time the sweep keeps an unattached blob.

`AshStorage.Operations.sign_blob_id/4` signs an id for a blob that exists, for
attaching it to a second record, or for a form that posts the current value
back:

```elixir
{:ok, signed_id} =
  AshStorage.Operations.sign_blob_id(post.cover_image.blob, MyApp.Post, :cover_image,
    actor: current_user,
    bind_actor?: true
  )
```

Signing an id for a blob that no attachment row references, and whose grace
period would end before the id, restarts the blob's grace period, as a detach
does. The function authorizes nobody: the code that calls it decides who gets
the id.

The action refuses an id with an `Ash.Error.Changes.InvalidArgument` on its
argument:

- "is an expired signed blob id" — the id was valid here, but its time is
  up. Prepare the upload again, or sign a new id.
- "is not a valid signed blob id" — anything else: not an id, signed with
  another secret, for another resource, attachment, tenant or actor, or naming
  a blob that does not exist, is a variant or is marked for purge. The error
  does not tell which; the reason is logged at the `:debug` level.

A blob resource without a `signing_secret` raises when an id is signed or
verified: that is a mistake in the application, not in the request.

## Analyzers and variants

A directly uploaded file gets everything its attachment declares, as a file
attached any other way does:

- eager analyzers run before the action's transaction;
- eager variants are generated after the analyzers, also before the
  transaction;
- `analyze: :oban` analyzers and `generate: :oban` variants are recorded on the
  blob, when the attachment row is written and in its transaction, and their
  jobs enqueued.

The server never had the bytes of a direct upload, so the eager steps download
them: once for all eager analyzers, when at least one of them accepts the
file's content type, and once more for each eager variant. That happens before
the action's database transaction, but while the action runs. Analyzers and
variants are eager unless declared otherwise. Files large enough to be worth
uploading directly are usually too large for that, so for those attachments
declare `analyze: :oban` and `generate: :oban`, or `generate: :on_demand` on
an attachment served through the application (`serve_through :app`), where the
first request to a variant's URL generates it:

```elixir
has_one_attached :video do
  analyzer MyApp.VideoInfo, analyze: :oban
  variant :poster, MyApp.PosterFrame, generate: :oban
end
```

## Phoenix LiveView example

```elixir
defmodule MyAppWeb.PostLive.Upload do
  use MyAppWeb, :live_view

  def mount(_params, _session, socket) do
    {:ok, attachment} = AshStorage.Info.attachment(MyApp.Post, :cover_image)

    {:ok,
     allow_upload(socket, :cover_image,
       accept: ~w(.jpg .jpeg .png),
       max_file_size: AshStorage.Info.max_size(attachment),
       external: &presign_upload/2
     )}
  end

  defp presign_upload(entry, socket) do
    {:ok, upload} =
      AshStorage.Operations.prepare_direct_upload(MyApp.Post, :cover_image,
        filename: entry.client_name,
        content_type: entry.client_type,
        byte_size: entry.client_size
      )

    meta = %{
      uploader: "AshStorage",
      url: upload.url,
      method: upload.method,
      headers: upload.headers,
      fields: upload.fields,
      signed_blob_id: upload.signed_blob_id
    }

    {:ok, meta, socket}
  end

  def handle_event("save", %{"title" => title}, socket) do
    [signed_id] =
      consume_uploaded_entries(socket, :cover_image, fn %{signed_blob_id: id}, _entry ->
        {:ok, id}
      end)

    MyApp.Post
    |> Ash.Changeset.for_create(:create, %{title: title, cover_image_signed_id: signed_id})
    |> Ash.create!()

    {:noreply, push_navigate(socket, to: ~p"/posts")}
  end
end
```

`"AshStorage"` names an uploader in the application's JavaScript, passed
to the `LiveSocket` in `uploaders:`, that sends the entry's file to `url`,
as in Step 2. An
attachment with `max_size :infinity` has no number for `max_file_size`;
give LiveView a limit of your choice there.

## `has_many_attached`

Direct uploads work the same way with `has_many_attached`. Each action call with a signed blob id appends a new attachment; an action attaches one id at a time:

```elixir
update :add_document do
  require_atomic? false
  argument :document_signed_id, :string, allow_nil?: true

  change attach_blob(:documents, argument: :document_signed_id)
end
```

## Options

`prepare_direct_upload/3` accepts:

| Option | Required | Default | Description |
|---|---|---|---|
| `:filename` | yes | | Original filename |
| `:byte_size` | yes | | The exact size of the file in bytes, a non-negative integer |
| `:content_type` | no | `"application/octet-stream"` | MIME type |
| `:checksum` | no | none | Expected checksum: a base64 MD5, bare or `"md5:<base64>"`, or `"sha256:<base64>"`; accepted where the target verifies it |
| `:upload_expires_in` | no | `900` | Seconds the target accepts the upload, up to the signed blob id's lifetime |
| `:metadata` | no | `%{}` | Custom metadata to store on the blob |
| `:expires_in` | no | a day, or the grace period when shorter | Seconds the signed blob id is valid, up to the grace period |
| `:bind_actor?` | no | `false` | Bind the signed blob id to the actor: a record whose primary key has no `nil` or empty part, a non-empty string or an integer |
| `:actor` | no | `nil` | The actor performing the operation |
| `:tenant` | no | `nil` | The tenant |
| `:scope` | no | `nil` | A value implementing `Ash.Scope.ToOpts` that supplies `:actor`, `:tenant` and the others; options given explicitly win |

## Keys and `path`

The blob's key is chosen when the upload is prepared, so it follows the attachment's `path` like a server-side attach does. There's no parent action yet, so the `path` function is called with a `nil` changeset. Use the context's `:actor` and `:tenant`, set from the options above, for a `path` that works in both flows:

```elixir
has_one_attached :cover_image do
  path fn ctx, _changeset -> "#{ctx.tenant}/covers/#{AshStorage.generate_key()}" end
end
```

Without a `path`, the key is prefixed with the tenant, if there is one. The key must follow the rules in [Storage keys](storage-keys.md); otherwise `prepare_direct_upload/3` returns `AshStorage.Error.Invalid` with the key and the reason, and creates no blob.

## AshJsonApi

Expose your actions as routes. For the prepare step, add a generic action:

```elixir
defmodule MyApp.Post do
  use Ash.Resource,
    extensions: [AshStorage, AshJsonApi]

  actions do
    create :create do
      accept [:title]
      argument :cover_image_signed_id, :string, allow_nil?: true

      change attach_blob(:cover_image, argument: :cover_image_signed_id)
    end

    action :prepare_cover_image_upload, :map do
      argument :filename, :string, allow_nil?: false
      argument :content_type, :string, default: "application/octet-stream"
      argument :byte_size, :integer, allow_nil?: false

      run fn input, _context ->
        AshStorage.Operations.prepare_direct_upload(__MODULE__, :cover_image,
          filename: input.arguments.filename,
          content_type: input.arguments.content_type,
          byte_size: input.arguments.byte_size
        )
        |> case do
          {:ok, %AshStorage.DirectUpload{} = upload} ->
            {:ok,
             %{
               signed_blob_id: upload.signed_blob_id,
               signed_blob_id_expires_at: upload.signed_blob_id_expires_at,
               url: upload.url,
               method: to_string(upload.method),
               headers: upload.headers,
               fields: upload.fields,
               expires_at: upload.expires_at
             }}

          {:error, error} ->
            {:error, error}
        end
      end
    end
  end

  json_api do
    routes do
      base "/posts"

      index :read
      get :read
      post :create
      post :prepare_cover_image_upload, route: "/prepare_cover_image_upload"
    end
  end
end
```

The client flow:

1. `POST /posts/prepare_cover_image_upload` with `{"filename": "photo.jpg", "content_type": "image/jpeg", "byte_size": 1234567}` — returns `{"signed_blob_id": "...", "signed_blob_id_expires_at": "...", "url": "https://...", "method": "put", "headers": {}, "fields": {}, "expires_at": "..."}` (`expires_at` is when the signed URL stops accepting the upload, `null` when the service does not report it)
2. `PUT` the file directly to the signed storage URL with any returned headers
3. `POST /posts` with `{"title": "My Post", "cover_image_signed_id": "..."}` — creates the post with the image attached

## AshGraphql

Same approach — the create mutation already accepts `cover_image_signed_id`, and a generic action mutation handles prepare:

```elixir
defmodule MyApp.Post do
  use Ash.Resource,
    extensions: [AshStorage, AshGraphql]

  graphql do
    type :post

    queries do
      get :get_post, :read
      list :list_posts, :read
    end

    mutations do
      create :create_post, :create

      # Prepare direct upload
      action :prepare_cover_image_upload, :prepare_cover_image_upload
    end
  end

  # ...same actions as the JSON:API example above
end
```

```graphql
# 1. Prepare
mutation {
  prepareCoverImageUpload(input: {
    filename: "photo.jpg"
    contentType: "image/jpeg"
    byteSize: 1234567
  }) {
    result {
      signedBlobId
      signedBlobIdExpiresAt
      url
      method
      headers
      fields
      expiresAt
    }
  }
}

# 2. Upload directly to the signed URL (outside GraphQL)

# 3. Create with blob attached
mutation {
  createPost(input: {
    title: "My Post"
    coverImageSignedId: "v1.eyJ..."
  }) {
    result {
      id
      coverImageUrl
    }
  }
}
```
