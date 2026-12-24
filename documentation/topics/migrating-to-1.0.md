# Migrating to 1.0

This guide lists the changes on the way to 1.0 that need action, newest last.
[What is stable in 1.x](stability.md) lists what 1.x releases keep.

## Procedures

- **S3 endpoint.** If `AWS_ENDPOINT_URL_S3` is set and the service has no
  `:endpoint_url`, requests now go to that endpoint, as presigned URLs
  already did. Set `:endpoint_url` to choose another.
- **Azure content type.** If an Azure service sets `content_type:`, each file
  is now stored with the type it was attached with, which is
  `application/octet-stream` when none was given, and the option applies only
  to an upload with no type at all. Nothing to change unless one type for
  every file was meant; then give that type when attaching.
- **`expires_in`.** `blob_url/2` with `:expires_in` now also limits a signed
  service URL. Remove the option where the service's lifetime was meant.
- **`generate`.** A variant declared without `generate` is now made when the
  file is attached. To keep it made on the first request, add
  `generate: :on_demand` to the variant; the attachment needs
  `serve_through :app`.
- **`blob_resource` of a host.** Delete the `blob_resource` line from each
  host's `storage` section. The host uses the blob resource its
  `attachment_resource` names.
- **`transform/4`.** Add a fourth parameter to each variant module's
  `transform`: `def transform(source_path, dest_path, opts, _source)`.
- **An analyzer that raises.** Nothing to change for most applications. If
  an analyzer raised to refuse a file, refuse it with `max_size`,
  `content_types` or a validation on the action instead: an analyzer that
  raises is now recorded as `"error"` and the attach succeeds. An
  `analyze: :oban` analyzer that raises no longer fails its job.
- **Two Disk services on one root.** If two Disk services of a blob resource
  have the same `:root`, or one root lies inside the other, give each a
  separate directory. Copy the old directory of the service whose root
  changes to the new root (a file there that the service has no blob row for
  does no harm), or only that service's files: the `key` of each blob row
  whose `service_name` is the service, or a Mirror or other service that
  stores through it, each at the same path below the new root. The blob rows
  stay as they are. If `AshStorage.Plug.DiskServe` serves that service, mount
  it with the new root as well. A mount serves one root, so two services that
  shared a mount need one each, with a different `:base_url`.
- **Keys end in an extension.** Files that are already stored keep their
  keys. The key of a new file ends in the extension of its content type, such
  as `.jpg`. Change code that expects a key to be 56 hex characters. A `path`
  function may go on returning a key without an extension; one is added.
- **Variant keys end in an extension.** Variants that are already generated
  keep their keys. The key of a new one ends in the extension of its content
  type. If a variant module converts a file to another type, return the new
  type from `transform`, as `{:ok, %{content_type: "image/webp"}}`; without
  it the variant has the source's type and the source's extension.
- **Disk secrets.** On each Disk service, replace `secret: value` with
  `url_secret: value` if its URLs are signed (its `Plug.DiskServe` mount has
  a `:secret`), and with `upload_secret: value` if it has an `:upload_url`. Use
  the same value for both to keep URLs and upload targets that are already
  given out valid. Mounts do not change. A service that still has `:secret` is
  reported when the blob resource compiles and by
  `AshStorage.Services.validate!/1`, and raises when it is used.
- **Unsigned Disk URLs.** The URL of a new file is `<base_url>/<key>`, and its
  download is named after the key. To name a download, add `?filename=` to
  the URL yourself, or sign the URLs. On an unsigned mount the key's
  extension now decides the content type before `?filename=`; if a `path`
  function ends keys in the extension of another type than the file's,
  change it, and sign the URLs of the files it has already named.
- **`Cache-Control` from `Plug.DiskServe`.** An unsigned mount now sends
  `Cache-Control: public` with each file. If shared caches must not keep the
  files, for example because a plug in front of the mount checks who may
  fetch them, set `cache_control: "private, no-cache"` on the mount. Remove a
  plug of yours that set `Cache-Control` in front of the mount, and set
  `cache_control:` on the mount instead.
- **`:cache_control` on an Azure service.** If a definition already has this
  option, which was undocumented, it is now also stored with each upload.
  For direct uploads from a browser, allow the request header
  `x-ms-blob-cache-control` in the storage account's CORS rules, or remove
  the option.

## Serving plugs now download by default

What changed in `AshStorage.Plug.DiskServe`:

- Every response carries `X-Content-Type-Options: nosniff`.
- `Content-Disposition` is always set. It is `attachment` unless the content type is in the mount's new `:inline` option, which defaults to `:none`.
- `?disposition=inline` has no effect; `?disposition=attachment` still forces a download.
- The `?filename=` value is encoded per RFC 6266, with quotes, backslashes, control characters and path separators removed.
- Only `GET` and `HEAD` are answered; anything else gets `405`. Answer CORS preflight requests before the mount.
- It accepts `:content_type_fallback`.

Who this affects: links that open a file in the browser, and `<iframe>`, 
`<embed>` or `<object>` previews, now download the file. `Content-Disposition` 
does not change how `<img>` tags load files.

What to do: allow the types you want rendered on the mount.

```elixir
forward "/files", AshStorage.Plug.DiskServe, 
  root: "priv/storage", 
  inline: :images
```

Use `:documents` to add PDFs, or a list of content types. See [Serving files](serving.md).

## Polymorphic attachments are matched on `record_type`

This affects attachment resources with no `belongs_to_resource`, where a row
names its owner with `record_type` and `record_id`.

What changed: the relationship that `has_one_attached` and `has_many_attached`
generate on a host resource now filters on `record_type` as well as on the
attachment name. Before, it matched on `record_id` and the name only, so two
resources that shared an attachment resource could load each other's files when
their records had equal ids. The `<name>_url`, `<name>_urls` and variant URL
calculations load through that relationship and change with it.

Who this affects: a row is now loaded only when its `record_type` is the record
type the attachment resource lists for the host resource (see the next
section). Rows stored under another value no longer load, for example rows your
code created with a different `record_type`.

Attaching, detaching, purging and the `dependent` option already matched on
`record_type`, so they were already skipping such rows.

What to do: list the hosts as the next section describes, and make the stored
values match them.

## Polymorphic attachment resources list their hosts

This affects attachment resources with no `belongs_to_resource`, and hosts of
an attachment resource whose `belongs_to_resource` entries leave them out.

What changed: such an attachment resource lists each resource that attaches
files through it, with the value stored in `record_type` for its rows. Before,
that value was the host's module name, for example `"Elixir.MyApp.Post"`, so
renaming or moving a module cut it off from its files.

```elixir
attachment do
  blob_resource MyApp.StorageBlob
  host "post", MyApp.Post
  host "comment", MyApp.Comment
end
```

An attachment resource has either `host` entries or `belongs_to_resource`
entries, not both, and lists each record type and each resource once.

Who this affects: every host of a polymorphic attachment resource. A host that
is not listed does not compile:

```text
MyApp.Post attaches files through MyApp.StorageAttachment, which stores
the owner of each row as a record type and does not list MyApp.Post.
Add it to that resource's `attachment` section:

    host "post", MyApp.Post

The first argument is stored in each attachment row's `record_type`.
To keep rows written before this was required, use the value they have:

    host "Elixir.MyApp.Post", MyApp.Post
```

What to do: add a `host` line for each host, then make the stored values
match. List them, and rewrite each one to the record type you chose. Use your
attachment table's name; [Database](database.md) describes the blob and
attachment tables.

```sql
SELECT record_type, count(*) FROM storage_attachments GROUP BY 1;

UPDATE storage_attachments SET record_type = 'post' WHERE record_type = 'Elixir.MyApp.Post';
```

Rows under the name a module had before a rename need the same update; a
record that was given a new file after the rename has a row under each value,
so for a `has_one_attached` remove the one you do not want first.

To change no data, list each host with the value its rows have, as the second
form in the error shows: `host "Elixir.MyApp.Post", MyApp.Post`.

`AshStorage.Info.record_type/1` returns the listed value, and `nil` for a host
whose attachment resource has a `belongs_to_resource` for it, where the foreign
key names the owner.

A host whose attachment resource has `belongs_to_resource` entries, but none
for it, no longer compiles either:

```text
MyApp.Comment attaches files through MyApp.StorageAttachment, which has
`belongs_to_resource` for other resources only. Add
`belongs_to_resource :comment, MyApp.Comment` to it, or use another attachment
resource.
```

Such a host could not work before: attaching tried to write its rows with
`record_type` and `record_id`, which that attachment resource does not have,
so no row could be written. Add the entry
the error shows and a migration for its foreign key, or point the host at a
polymorphic attachment resource.

## `AshStorage.Transformer` and `Operations.attach_many/1` are removed

`AshStorage.Transformer` was unused, so it was removed until a clear use case
for it is established. To produce a variant, implement 
`AshStorage.Variant`: its `transform/4` takes the same arguments and what is
known of the source, and returns `{:ok, metadata}` instead of `:ok`. It has an `accept?/1` callback for the 
content types it handles.

AshStorage.Operations.attach_many/1 was removed because its implementation
did not actually match the stated semantics, i.e. it simply called `attach/4`
on each item individually, rather than actually optimizing for a bulk import.
We may add this API back once proper bulk import semantics can be established.
For migrating, simply replace calls of `attach_many/1` with the following,
which is equivalent:

```elixir
results =
  Enum.map(items, fn {record, name, io, opts} ->
    AshStorage.Operations.attach(record, name, io, opts)
  end)
```

## Storage keys are now validated, with more restrictive rules than before

What changed: the key of every new file is checked by `AshStorage.Key.validate/1`
before anything is uploaded and before a blob record is created. A key is made
of segments separated by `/`, and a segment may contain only ASCII letters,
digits, `.`, `_` and `-`, and must not end with `.`. A key must be 1 to 1024
bytes long, must not start or end with `/`, and must have no empty, `.` or `..`
segment. A key that breaks a rule is rejected, never rewritten. See
[Storage keys](storage-keys.md).

Who this affects:

- An attachment whose `path` function returns such a key. Attaching, file
  arguments and `AshStorage.Operations.prepare_direct_upload/3` now fail with
  `AshStorage.Error.Invalid`, with the key and the reason, instead of
  storing the file. Typical
  causes are a file name or another value from a user in the key (a
  space, a non-ASCII letter, a backslash), a leading `/`, or an empty
  interpolated value that leaves `//` or a trailing `/` in the key.
- Variants of a file whose stored key breaks a rule before its last segment,
  for example `org:123/3f9a` or `/3f9a`. A variant's key is the source's
  key with the last segment replaced, so it is rejected too and the variant is
  not generated. A source key that breaks a rule only in its last segment
  still gets variants.
- Callers of AshStorage.resolve_key/3 and AshStorage.resolve_variant_key/1,
  which now return `{:ok, key}` or `{:error, error}` instead of the key. Both
  are internal now; see "Internal modules and functions are hidden".

Files that are already stored keep their keys. The keys are not checked again,
and the files can still be read, served and purged as before, except on S3
for a key that holds `%`, `?` or `#`: see "S3 requests carry the key
percent-encoded".

What to do: make the `path` function return a valid key. Leave values that come
from a user out of it, or make them safe first; see
[Values from user input](storage-keys.md#values-from-user-input).

## A tenant must work as one key segment

This affects attachments without a `path` function on resources that use
multitenancy.

What changed: the tenant is the first segment of the key, `<tenant>/<key>`.
Before, it was joined to the key as it was, so the tenant `"acme/eu"` produced
two segments and `".."` pointed outside the store. Now a tenant that contains
`/` or any character other than ASCII letters, digits, `.`, `_` and `-`, or that
is `.` or `..` or ends with `.`, fails the operation with
`AshStorage.Error.Invalid` with the reason `{:tenant, reason}`. It is not
encoded. UUIDs,
integers and names such as `org_42` are fine; `org:123`, an email address or a
name with a space are not.

What to do: add a `path` function that builds the key from the tenant. For
tenants that contain `/` and are otherwise valid, this one keeps the old layout:

```elixir
has_one_attached :avatar do
  path fn ctx, _changeset -> "#{ctx.tenant}/#{AshStorage.generate_key()}" end
end
```

`ctx.tenant` is the tenant as it was given to the action. If that is a struct,
convert it first with `Ash.ToTenant.to_tenant(ctx.tenant, ctx.resource)`.

For tenants with other characters the old layout cannot be kept. Map the tenant
to a valid segment, as [Tenant prefixes](storage-keys.md#tenant-prefixes)
shows. New files then go under the new prefix. Files that are already stored
keep their keys and are still found, because the key is on the blob record.

## The Disk service writes owner-only files

What changed: `AshStorage.Service.Disk` gives every file it writes the mode
`0600`, and every directory it creates the mode `0700`. Before, both followed
the umask of the process, which usually meant `0644` and `0755`. Directories
that already exist keep their mode, and files that are already stored are not
touched. A failed upload now returns `{:error, reason}` when a directory
cannot be created, where it raised before.

Who this affects: setups where another operating system user reads the files,
for example a web server that serves the storage root itself, or a backup job
that runs under its own account.

What to do: nothing, when only the application reads the files (through
`AshStorage.Plug.DiskServe` or `AshStorage.Plug.Blobs`). Otherwise set
`owner_only: false` on the service and control the modes with the umask as
before:

```elixir
service {AshStorage.Service.Disk, root: "priv/storage", base_url: "/files", owner_only: false}
```

To tighten the files that are already stored, run `chmod -R go-rwx` on the
storage root once.

## Disk URLs no longer end with the filename

What changed: the `url/2` function of `AshStorage.Service.Disk` built
`<base_url>/<key>/<filename>` when it knew the blob's filename. It now builds
`<base_url>/<key>?filename=<filename>`, and `AshStorage.Plug.DiskServe` takes
the whole request path below the mount as the key, so keys that contain `/`,
such as keys with a tenant prefix or from a `path` function, can be served. A
URL of the old shape gets `404`. The URL calculations now pass the blob's
filename and content type as the context's `:filename` and `:content_type`, and
no longer set the undocumented `:original_filename` service option, which the
Disk service no longer reads. (A key that ends in a known extension gets no
`?filename=`; see "Procedures".) The plug also resolves keys with the Disk service's
rules, so a symbolic link under the root that leads outside it, or that has an
absolute target, is no longer served and gets `404`.

Who this affects: applications that serve files with `AshStorage.Plug.DiskServe`
and stored Disk URLs somewhere (rendered pages, emails, a cache); code that
passed `:original_filename` to `Disk.url/2`; custom services that read
`service_opts[:original_filename]` in `url/2`; and storage roots that contain
symbolic links.

What to do: generate stored URLs again from the URL calculations or
`AshStorage.Operations.blob_url/2` instead of keeping them; both pass the
blob's filename, so `:original_filename` is not needed:

```elixir
{:ok, url} = AshStorage.Operations.blob_url(blob)
```

In a custom service, read the filename from the URL options that `url/3`
gets instead of `service_opts[:original_filename]`; they hold the blob's
content type as well. See "A service gives URLs through `url/3`" and "The
context carries no filename or content type".

Replace a symbolic link that leads outside the root, or that has an absolute
target, with a relative link that stays inside the root, or with a copy of the
file. See [Keys in requests](storage-keys.md#keys-in-requests).

## Signed URLs use a new token

What changed: a signed URL carries one `token` parameter,
`?token=v1.<payload>.<signature>`, in place of `?token=…&expires=…`. The token
holds the storage key, the issue time, the expiry and, when they are set, the
disposition, the filename and the content type, and it is bound to the
`download` purpose. `AshStorage.Plug.DiskServe` accepts only this format.
On a signed mount it takes the disposition, the filename and the content
type from the token and ignores the `disposition` and `filename` query
parameters. The module AshStorage.Token is internal (#105): code outside the
library no longer signs or verifies tokens.

Who this affects: every application with a `:secret` on a serving plug or on
the Disk service. Signed URLs issued before the upgrade get `403`; by default
they last an hour. During a rolling deploy, instances on the old and the new
version reject each other's URLs. Code that called `Token.sign/3`, or that
added `disposition` or `filename` to a signed URL by hand, also has to change.

What to do: deploy all instances together, or accept that signed URLs fail
for up to their lifetime. Build the URL of a blob with
`AshStorage.Operations.blob_url/2`, which signs the blob's filename and
content type, and pass a download to it instead of appending it:

```elixir
{:ok, url} = AshStorage.Operations.blob_url(blob, disposition: :attachment)
```

For a file under the mount's root that has no blob row, call the Disk
service's `url/3` with the mount's `:secret` as its `:url_secret`; it gives a URL that
`AshStorage.Plug.DiskServe` serves:

```elixir
ctx = AshStorage.Service.Context.new(root: root, base_url: "/files", url_secret: secret)

{:ok, url} =
  AshStorage.Service.Disk.url("exports/report.csv", ctx, %AshStorage.Service.UrlOptions{
    disposition: :attachment,
    filename: "report.csv"
  })
```

## Signed Disk URLs carry the blob's content type

What changed: when the Disk service has a `:secret`, the URLs from the URL
calculations sign the blob's recorded content type, and
`AshStorage.Plug.DiskServe` uses it before the extension of the filename or the
key. Before, only those extensions counted, so a file with a generated key and
no extension in its filename never rendered inline.

Who this affects: signed `AshStorage.Plug.DiskServe` mounts with `:inline`.
Files whose recorded content type is in the mount's `:inline` list now render
inline, also when their key and filename have no extension.

What to do: nothing, if that is what the `:inline` list is meant to allow. The
recorded type is what the uploader declared, and `nosniff` keeps the browser
from reading the file as anything else; the mount's `:inline` list still
decides what renders. Narrow the list if it allows more than you want to
render.

## Purging removes variants, keeps shared blobs and deletes files after the commit

What changed: attaching a file to a `has_one_attached` that already has one
removes the old file the same way `purge_<name>` does.

- `purge_<name>`, a replacement, the `dependent` option and the `:purge_blob`
  action remove a blob's variants before the blob. On Postgres a blob with a
  variant could not be purged or replaced at all; on data layers without
  foreign keys the variant rows and files were left behind.
- `purge_<name>`, a replacement, the `dependent` option and the `:purge_blob`
  action remove a blob only when no other attachment row references it. The
  `:purge_blob` action refuses a blob in use with
  `AshStorage.Error.PurgeRefused`; before, it removed
  the blob it was given, which only data layers without foreign keys allowed.
  The check counts every row in the caller's tenant, also rows the caller's
  read policies would hide. A blob found `:purging` while an attachment row
  references it is put back to `:stored` and logged, so `:purging` is no
  longer one-way.
- `AshStorage.Operations.purge_marked/2` purges the blobs of a blob resource
  that are `:purging`, such as those whose job ran out of attempts. It returns
  three counts: `purged`, `restored` (blobs in use, put back to `:stored`)
  and `errors`, one `{blob_id, reason}` per blob that stays `:purging`.
- The check reads every attachment resource of the blob resource, on every
  data layer: a blob attached through two attachment resources is kept until
  its last attachment row goes. Before, only the purged record's attachment
  resource was read; on Postgres the other row's foreign key then refused the
  purge, and elsewhere the blob and its file were removed under that row.
  Each attachment resource now defines a module
  `AshStorage.Registry.Attachments.<YourResource>` in your application, which
  tools that list modules will show. A host uses the blob resource its
  `attachment_resource` names.
- `purge_<name>` and a replacement delete the files after the transaction
  commits, as the `dependent` option already did, or leave them to the
  trigger's job; see the next section. A failure later in the same action no
  longer leaves rows that point at deleted files.
- A file that cannot be deleted no longer fails `purge_<name>` or a
  replacement: the attachment row is gone, the blob stays `:purging` with its
  file, and a warning names the blob, the service and the key.

Who this affects: code that relied on `purge_<name>` or a replacement failing
when the service could not delete the file. It now succeeds and logs a
warning, and the object stays in the store until a later purge deletes it.

What to do: nothing, for most applications. Watch the logs for the warning if
you need to know about objects left behind. An application that attaches one
blob to several records should know that purging one of them keeps the file.

## A purge marks the blob; the file goes after the commit or in the job

What changed: a blob that loses its last attachment row, through
`purge_<name>`, a replacement or a `dependent: :purge` host destroy, is
marked `:purging` in that action. Only the blob resource's `:purge_blob`
action destroys blob rows and deletes files.

- With an AshOban trigger named `:purge_blob`, `purge_<name>` and a
  replacement leave the file to the trigger's job, as `dependent: :purge`
  already did. The job is enqueued in the transaction that marks the blob.
- Without the trigger the action runs `:purge_blob` once its transaction has
  ended. Inside a transaction the caller opened nothing is deleted before it
  commits, and a rollback keeps the rows and the file; the blob stays
  `:purging` after a commit. Call `AshStorage.Operations.purge_marked/2` for
  those blobs, for example from a scheduled job.
- A file that cannot be deleted keeps its blob row in `:purging`, and a
  later purge tries again, instead of losing the row and leaving the object
  in the store. On data layers without transactions each file is deleted
  before its row for the same reason.
- A fixed key stays taken until its blob is purged.
- Every purge deletes through the service its blob's row names, as that
  name is defined when the purge runs; see "A blob's row names its service".

Who this affects: code that expects the file to be gone when `purge_<name>`
or a replacement returns, with the trigger or inside its own transaction;
applications without the trigger that purge inside a transaction they open.

What to do: with the trigger, nothing. Without it, call
`AshStorage.Operations.purge_marked/2` from a scheduled job if you purge or
replace attachments, or destroy records, inside a transaction you open. A
custom service: `delete/2` must return `:ok` for a key that holds no
file, as the bundled services do: the library deletes the key of an upload
that failed part way, and purges variant rows that were never generated.

## File arguments run the whole attachment declaration

What changed: the change that attaches a file from an action argument runs
the same steps as the generated `attach_<name>` action. A file attached
through a file argument now gets the attachment's eager variants, has its `generate: :oban` variants
recorded and enqueued, and sets `pending_analyzers` for `analyze: :oban`
analyzers, so their job runs instead of being cancelled. An existing
`has_one_attached` file is replaced on create actions too, not only on
updates.

Who this affects: attachments with variants or `analyze: :oban` analyzers that
are written through a file argument. They start getting them; blobs attached
before the upgrade are not back-filled. Upsert actions with a file argument:
each call used to add an attachment row next to the existing one, and now
replaces it. Duplicate rows left by earlier upserts stay until the next
replacement, which removes them.

What to do: nothing. To back-fill variants or background analysis for files
attached before the upgrade, attach them again, or generate the variants and
run the analyzers yourself.

## Direct uploads run analyzers and variants

What changed: attaching a directly uploaded blob with
`AshStorage.Changes.Builtins.attach_blob/2` runs the attachment's analyzers and variants,
as the other ways of attaching a file do. Eager analyzers run in the action,
eager variants are generated, and `analyze: :oban` analyzers and `generate: :oban` variants are
recorded and enqueued. Before, a directly uploaded file got none of them.

The eager steps need the file's bytes, which the server never had, so the
action downloads the object from the service: once for all eager analyzers,
when one of them accepts the content type, and once more for each eager
variant, before the action's transaction.

The blob is also confirmed before the record is written, not after: an unknown
blob id or a checksum mismatch now fails the action before anything is saved.
A blob that is a variant of another blob, or that is marked for purge, is
refused like an id that is not valid; see "`attach_blob/2` takes a signed blob
id" below.

Who this affects: every attachment that is written through a direct upload and
declares analyzers or variants. Analyzers are eager unless declared otherwise,
so an attachment with an analyzer and no `analyze: :oban` now downloads every
directly uploaded file during the action. Code that expected a record to be
created even when its blob id was wrong, on a data layer without transactions,
no longer gets that record.

What to do: review each attachment used with direct uploads. For large files
declare `analyze: :oban` on its analyzers and `generate: :oban` on its
variants, or `generate: :on_demand` on an attachment served through the
application (see "A variant's URL no longer generates it" below).

## Host resources need a single primary key attribute

What changed: attachments find and write their host record by the resource's
primary key attribute, whatever its name. Before, they always used `:id`. A
resource that declares attachments and does not have exactly one primary key
attribute no longer compiles, with a `Spark.Error.DslError` in its `storage`
section:

```text
MyApp.Post declares attachments, and AshStorage identifies the record an
attachment belongs to by a single primary key attribute. The resource's
primary key is made of :id, :org.
```

Who this affects:

- Resources with attachments and a composite primary key. If the key included
  `:id`, records that shared an `:id` also shared their attachments, without
  any error. Those resources now fail to compile. That includes a key whose
  `:id` is unique on its own, such as a partitioned table keyed
  `(id, org_id)`, which worked before.
- Resources whose single primary key has another name, such as
  `attribute :slug, :string, primary_key?: true`. With a polymorphic
  attachment resource they now work; before, they failed to compile with an
  error about the missing `:id` field. With `belongs_to_resource` on the
  attachment resource they still do not: the relationship it generates expects
  `:id` on the host.

What to do: give a resource with attachments a single primary key attribute,
for example a `uuid_primary_key :id`, and turn the rest of a composite key into
an identity. When `:id` is unique on its own, as in the partitioned table
above, declare only `:id` as the Ash primary key (`primary_key?: true`) and
leave the database's key as it is. If you generate migrations from your
resources, check the next generated migration before running it: the
database's key must stay as it is. Attachments written before for a composite key that included
`:id` are found by that `:id` value, so check whether records shared them.

## `attach_file/2` and `attach_blob/2` are imported into resources

What changed: the `AshStorage` extension imports
`AshStorage.Changes.Builtins.attach_file/2` and
`AshStorage.Changes.Builtins.attach_blob/2` into every resource that uses it,
so actions can write `change attach_file(:cover_image)` and
`change attach_blob(:cover_image, argument: :cover_image_blob_id)`.

The `change` entries of each create and update action that attach from an
argument are also checked when the resource compiles. An attachment the
resource does not declare, or an argument the action does not have, is
reported as a warning naming the action. If it is left in, an action with a
wrong attachment fails when it is given a file or blob id and attaches nothing
when it is not; an action without the argument never attaches anything. With
`mix compile --warnings-as-errors` the warning fails the build. Changes in
the resource's `changes` section are not checked.

Who this affects: a resource module that defines its own function named
`attach_file` or `attach_blob` with one or two arguments and calls it inside
the module. That call now clashes with the import and the module does not
compile. Code interface functions with those names are not affected. An action
whose change tuple names a wrong attachment or argument, or an argument that
is only set programmatically and not declared on the action, now gets the
warning.

What to do: rename such a local function. Of the module tuples, only the
one for a signed blob id, which `attach_blob/2` expands to, keeps working;
the two for file arguments are removed, see the next section. Write
`change attach_blob(...)` rather than the tuple, whose module is internal.

## `attach_file/2` replaces `HandleFileArgument` and `AttachFile`

What changed: `AshStorage.Changes.HandleFileArgument` and
`AshStorage.Changes.AttachFile` are removed. A resource that still names one of
them in a `change` compiles with a warning that names the action and the
replacement, and the action raises an `UndefinedFunctionError`, wrapped in an
Ash error, every time it is called, whether a file is passed or not. Search
your code for both module names.
`change attach_file(:cover_image)` is the one way to attach a file from an
action argument; see `AshStorage.Changes.Builtins.attach_file/2`.

For `HandleFileArgument`, replace the tuple and nothing else:

```elixir
# before
change {AshStorage.Changes.HandleFileArgument,
        argument: :cover_image, attachment: :cover_image}

# after
change attach_file(:cover_image)
```

For `AttachFile`, replace the tuple the same way, and read on. `AttachFile`
attached the file by running the generated `attach_<name>` update action on
the record once the action had saved it. `attach_file/2` attaches inside the
action it is used in, and no second action runs. So these stop applying to a
file argument:

1. policies that match the attach action, by its name or by the action type
   `:update`;
2. changes and validations the resource declares for update actions;
3. notifiers and pub-sub messages for that update;
4. the update timestamp: `updated_at` was bumped right after a create;
5. extensions that record updates, such as audit logs.

Also:

- the result now carries `<name>_blob` and `<name>_attachment` metadata;
- an update action with `attach_file/2` needs `require_atomic? false`;
- eager analyzers run before the record is written, so a failing upload fails
  the action before anything is saved.

Who this affects: every resource that uses either module.

What to do: replace the tuple with `attach_file/2`. If you relied on one of
the five points above, there are two ways out.

- Move the rule to the action that takes the file: a policy on that action,
  or a change with `where: [present(:cover_image)]`.
- Keep the second action: call `AshStorage.Operations.attach/4` from an
  `after_action` hook. It runs the generated `attach_<name>` action with
  everything it carries:

```elixir
create :create do
  accept [:title]
  argument :cover_image, :file, allow_nil?: true

  change fn changeset, context ->
    Ash.Changeset.after_action(changeset, fn changeset, record ->
      case Ash.Changeset.get_argument(changeset, :cover_image) do
        nil ->
          {:ok, record}

        file ->
          filename =
            case Ash.Type.File.filename(file) do
              {:ok, filename} -> filename
              _ -> "upload"
            end

          content_type =
            case Ash.Type.File.content_type(file) do
              {:ok, content_type} -> content_type
              _ -> "application/octet-stream"
            end

          opts =
            Ash.Context.to_opts(context, filename: filename, content_type: content_type)

          with {:ok, %{record: record}} <-
                 AshStorage.Operations.attach(record, :cover_image, file, opts) do
            {:ok, record}
          end
      end
    end)
  end
end
```

The hook returns the record from the attach result. The attach runs inside
the outer action's transaction, so a file it replaces is deleted before that
transaction commits.

## `scope:` on `AshStorage.Operations`

What changed: the functions of `AshStorage.Operations` that take options
accept `scope:`, a value implementing `Ash.Scope.ToOpts`, as Ash's 
functions do. It supplies the actor, tenant, `authorize?`, tracer and context;
options given explicitly win over the scope's. `attach/4`, `detach/3`,
`detach_all/3` and `purge/3` already passed it to the host action;
`prepare_direct_upload/3`, `download/2`, `stream_download/2` and
`run_analyzer/3` now read it too. A context given explicitly is merged with
the scope's, its keys winning, as Ash does.

AshStorage now requires Ash 3.37 or later, for the URL calculations described
in "URL calculations follow the read policies of attachments and blobs" below.
`scope:` needs less: `Ash.Scope` exists from 3.5.13, and from 3.5.27 Ash's
handling of `scope:` merges the scope's context with the caller's, which the
functions that hand `scope:` on to Ash rely on.

Who this affects: applications on an Ash older than 3.37, which have to update
Ash. Nothing else changes for code that works today.

What to do: update Ash to 3.37 or later. Pass `scope:` instead of `actor:` and
`tenant:` if you prefer.

## Policies on blob and attachment resources

What changed: the calls AshStorage makes for itself still carry the caller's
actor, tenant and `authorize?`, and now also the private context
`%{ash_storage?: true}`. They are its calls to blob and attachment rows:
storing, analyzing, linking, replacing and purging a file, generating
variants, and the background jobs.

The marker is never on the caller's call to a host action, such as
`attach_<name>`. The new policy check `AshStorage.Checks.AshStorageInteraction`
matches it, so a blob or attachment resource can allow the library's calls
with a bypass and deny everything else:

```elixir
policies do
  bypass AshStorage.Checks.AshStorageInteraction do
    authorize_if always()
  end
end
```

Who this affects: nobody who does not use the check. The marker is in the
private context, which a policy only sees when it asks for it, and Ash does not
pass private context on to nested calls.

What to do: nothing. To lock the blob and attachment resources down to the
library, add the bypass. A host resource that adds it allows the analyzer
job's write-back too.

See [Authorization and multitenancy](authorization.md) for the recommended
policies.

## `prepare_direct_upload/3` creates its blob as one of the library's calls

What changed: `AshStorage.Operations.prepare_direct_upload/3` creates the blob
with the caller's actor, tenant, `authorize?`, tracer and context (directly or
through `scope:`) and the private marker above, like the library's other
calls. Before, it passed the caller's other options to the blob's `:create`
action as they were.

Who this affects: applications whose blob resource has the
`AshStorage.Checks.AshStorageInteraction` bypass. With it, the blob
resource's create policies no longer decide who may start a direct upload.
Without the bypass nothing changes. Other Ash options, such as `load:` or
`domain:`, are no longer passed to the blob's create action.

What to do: authorize the caller before you call
`prepare_direct_upload/3`. The function has no host record and no host action
to do it. [Authorization and multitenancy](authorization.md#direct-uploads)
has an example.

## Background jobs get the caller's actor and tenant

What changed: the analyzer, variant and purge jobs AshStorage enqueues now
carry the actor and the tenant of the call that enqueued them.

- The actor is stored when the trigger, or the `:ash_oban` application config,
  has an actor persister. The job then runs as the actor that attached or
  removed the file, instead of with no actor. Without a persister nothing
  changes for the actor.
- The tenant is stored as `Ash.ToTenant` converts it for the blob resource, so
  a struct tenant works with background analyzers and variants. Before, an
  attach with a struct tenant and an `analyze: :oban` analyzer failed, because
  the struct could not be written to the job arguments or the analyzer entry.
  The tenant is converted the same way where it is recorded on an analyzer's
  entry: for the blob resource on the entry, for the host resource on its
  write target.
- The `:purge_blob` jobs of an asynchronous `dependent` purge carry a tenant
  for the first time. Before, they ran without one, and under multitenancy
  their read of the blob failed.

Who this affects: applications with an AshOban actor persister, and
applications with multitenant blob resources and AshOban triggers. The
persister's `store/1` is now called in the caller's action, so a persister that
raises for an actor now fails that action. A job whose actor cannot be restored
falls back to the trigger's `default_actor` (AshOban 0.8.11 or later).

What to do: make sure the actor persister can store every actor that attaches
or removes files. The converted tenant must be something the job arguments can
hold, a string or a number. Nothing stored has to be migrated: string and
number tenants were stored as they are converted. A workaround for the missing
tenant on `:purge_blob`, such as `use_tenant_from_record?` on the trigger,
keeps working. See [Authorization and multitenancy](authorization.md#background-jobs)
for the actor a job runs as.

## `write_attributes` is removed

What changed: the analyzer option `write_attributes` is gone, and with it the
update action `:write_analyzer_attributes` that AshStorage generated on a host
for a background analyzer, and the `write_error` argument of the blob
resource's `:complete_analysis` action. An analyzer's result stays on the
blob; AshStorage no longer copies it to the host record, eagerly or in the
background.

Who this affects: every application with an analyzer that declares
`write_attributes`. Its host resource no longer compiles: Spark refuses the
unknown option.

What to do: remove the option, and use the result in one of the ways the
[Analyzers](analyzers.md#using-results-on-the-host-record) guide shows:

- a calculation on the host that reads the result from the blob, such as
  `expr(type(get_path(cover_image.blob.analysis, ["image_dimensions", "width"]), :integer))`. It
  needs no column and filters and sorts in the database; the attribute it
  replaces can be dropped;
- for an eager analyzer, a change declared after `attach_file/2` in the
  attaching action, which reads the blob from the record's metadata,
  `:<name>_blob`, and sets the column in the same transaction;
- for a background analyzer, a notifier on the blob resource for its
  `:complete_analysis` action, which finds the host records through the
  attachment rows of the blob and sets the column.

A host no longer needs a policy for the library's read and update of the host
record, since there are none: the `AshStorage.Checks.AshStorageInteraction`
bypass on a host resource can go. Analyzer entries that a job wrote before
the upgrade may still have `"write_attributes"`, `"write_target"` and
`"write_error"` keys; nothing reads them.

## Analyzers have names

What changed: an analyzer has a name, unique within its attachment:
`analyzer :dimensions, MyApp.ImageDimensions`. `analyzer MyApp.ImageDimensions`
still works and is named after the module's last segment, underscored
(`:image_dimensions`). Two analyzers with one name in an attachment are a
compile error, which lists both. The analyzer's definition, as
`AshStorage.Info.attachments/1` returns it, has a `name` field.

Who this affects: attachments that declare one module twice, which before
shared one entry on the blob, and attachments with two modules whose last
segments are the same, such as `MyApp.Images.Info` and `MyApp.Docs.Info`.

What to do: name the second analyzer, `analyzer :other_name, MyApp.Module`.

## Analyzer jobs run the analyzer as it is declared now

What changed:

- The analyzer job, and `AshStorage.Operations.run_analyzer/3`, run an
  analyzer with the module and options of its declaration when they run,
  found through the attachment rows that hold the blob. Before, they used
  the options stored on the analyzer's entry at attach time, as JSON, so an
  option whose value was an atom or a tuple reached the analyzer changed.
- An analyzer entry holds its status and, for a failure, its reason. It no
  longer stores `"opts"` or `"tenant"`.
- A pending entry that no attachment holding the blob declares any more is
  marked `"stale"` and not run. Before, the job ran the module the entry
  named, whatever the attachment declared.
- A job, or a `run_analyzer/3` call, without a tenant runs in the tenant of
  the blob's row on a blob resource with attribute multitenancy. Before, it
  used the tenant stored on the entry.
- Attaching a blob that already has analyzer entries adds entries for the
  analyzers it has none for, or a `"stale"` one, and keeps the others. An
  analyzer that completed, failed or was skipped does not run again, eager
  or in the background, and the job is enqueued only when the blob has
  pending analyzers. Before, every attach replaced the entries and ran every
  analyzer again.
- An attach records the pending entries of `analyze: :oban` analyzers, and
  sets `pending_analyzers`, when it writes the attachment row, in the same
  transaction, so that a job never starts before the row it resolves the
  analyzer through is there. Before, both were written before the action's
  transaction, with the eager analyzers' entries.

Who this affects: applications whose analyzers take options that are not
plain JSON values, that read `"opts"` or `"tenant"` from an entry, that rely
on a second attach of a blob running its analyzers again, or that keep
blob and attachment resources in different repos.

What to do: nothing for stored data: entries written before keep their
`"opts"` and `"tenant"` keys, which nothing reads. To run an analyzer on a
blob again, call `AshStorage.Operations.run_analyzer/3`. Keep blob and
attachment resources in one repo: a job finds an analyzer through the
attachment rows, and the attach's write of the row and its mark on the blob
commit together only when both are in one transaction.

## `analyzers` becomes `ash_storage`, with entries by name

What changed:

- The blob attribute `analyzers` is replaced by `ash_storage`, a private map
  that is not writable and not nullable, with the library's bookkeeping on the
  blob. The analyzers' entries are under `"analyzers"`, keyed by the
  analyzer's name instead of its module:
  `%{"v" => 1, "analyzers" => %{"image_dimensions" => %{"status" => "complete"}}}`.
  A service's `upload/3` can no longer return analyzer entries.
- `AshStorage.Operations.run_analyzer/3` takes the analyzer's name,
  `run_analyzer(blob, :image_dimensions)`, instead of its module.
- The blob resource's `:complete_analysis` action takes the arguments
  `analyzer` (the name), `status`, `result` and `error`, instead of
  `analyzer_key`, `status`, `metadata_to_merge` and `error`. It is no longer
  atomic: it reads the blob's row again under the lock on it and writes the
  entry from that row, on every data layer. An `analyzer` the blob has no
  entry for is an `Ash.Error.Changes.InvalidArgument` and writes nothing;
  before, it raised on ETS and was not refused on Postgres.
  A `status` other than `"complete"`, `"error"`, `"skipped"` or `"stale"` is
  refused the same way. `AshStorage.BlobResource` documents when the action
  runs.
- `:run_pending_analyzers` runs without a transaction. The download and the
  analyzers no longer hold the blob's row, and each analyzer's outcome is
  written separately: an outcome recorded before the job fails stays, and
  the job retries only what is still pending. A change or hook of
  yours on that action no longer runs in a transaction with the analyzers'
  writes.

Who this affects: every application with a blob table; code that reads
`blob.analyzers`, calls `run_analyzer/3`, or calls or hooks into
`:complete_analysis`; and blob resources with a calculation over `analyzers`,
such as `calculate :analysis, :map, expr(analyzers)`, which this guide
suggested before and which no longer compiles.

What to do:

1. Generate the migration, answering no when the generator asks whether
   `analyzers` is renamed to `ash_storage`. It adds `ash_storage` and drops
   `analyzers`. Between the two, copy the entries over, naming each analyzer
   module as your DSL names it. Entries of modules you do not list are
   dropped. The migration then reads:

   ```elixir
   def up do
     alter table(:storage_blobs) do
       add :ash_storage, :map, null: false, default: %{}
     end

     # Each analyzer module, with the name it has in your DSL
     execute """
     WITH names (module, name) AS (
       VALUES ('Elixir.MyApp.ImageDimensions', 'image_dimensions'),
              ('Elixir.MyApp.FileInfo', 'file_info')
     )
     UPDATE storage_blobs AS b
     SET ash_storage = jsonb_build_object(
           'v', 1,
           'analyzers', coalesce((
             SELECT jsonb_object_agg(
                      names.name,
                      jsonb_strip_nulls(jsonb_build_object(
                        'status', entry.value ->> 'status',
                        'error', entry.value ->> 'error')))
             FROM jsonb_each(b.analyzers) AS entry
             JOIN names ON names.module = entry.key
           ), '{}'::jsonb))
     WHERE b.analyzers IS NOT NULL AND b.analyzers <> '{}'::jsonb
     """

     execute """
     UPDATE storage_blobs AS b
     SET pending_analyzers = EXISTS (
       SELECT 1
       FROM jsonb_each(coalesce(b.ash_storage -> 'analyzers', '{}'::jsonb)) AS entry
       WHERE entry.value ->> 'status' = 'pending')
     WHERE b.pending_analyzers
     """

     alter table(:storage_blobs) do
       remove :analyzers
     end
   end
   ```

   Old code cannot run against the new column, so stop it before you
   migrate, or keep the `remove` for a later migration.
2. Read `blob.ash_storage["analyzers"]["<name>"]` where you read
   `blob.analyzers["<module>"]`, and pass names to `run_analyzer/3`.
3. In a notifier or change on `:complete_analysis`, read the `analyzer` and
   `result` arguments.
4. Delete a calculation over `analyzers`.

## Analyzer results are in `analysis`, by analyzer name

What changed:

- Blobs have a public, read-only attribute `analysis`, a map that is not
  nullable. An analyzer's result is stored there under the analyzer's name,
  with string keys at every depth, instead of being merged into `metadata`:
  `blob.analysis["image_dimensions"]["width"]` where it was
  `blob.metadata["width"]`. Two analyzers that return the same key no longer
  overwrite each other. A result stays until the analyzer completes again on
  the blob.
- The library no longer writes a blob's `metadata` for analyzers: it is the
  caller's.
- A variant transform's keys other than `:content_type` and `:filename` are
  stored in the variant row's `analysis` under `"transform"`, with string
  keys, instead of its `metadata`.
- A blob resource can no longer declare a calculation or another field named
  `analysis`: the resource does not compile ("field/association :analysis
  already exists on schema").

Who this affects: code that reads analyzer results or transform keys from
`metadata`, calculations over them, and blob resources with a field named
`analysis`.

What to do:

1. Generate the migration; it adds the `analysis` column with `{}` for the
   rows you have.
2. Read results from `analysis["<analyzer name>"]`, and transform keys from
   a variant's `analysis["transform"]`. A calculation such as
   `expr(type(get_path(cover.blob.metadata, ["width"]), :integer))` becomes
   `expr(type(get_path(cover.blob.analysis, ["image_dimensions", "width"]), :integer))`.
3. Results of blobs analyzed before the upgrade stay in `metadata`, and
   their `analysis` is empty. Either keep reading `metadata` as a fallback
   for those blobs, or run the analyzers again, which stores their results in
   `analysis`:

   ```elixir
   MyApp.StorageBlob
   |> Ash.Query.filter(analysis == %{} and is_nil(variant_of_blob_id))
   |> Ash.stream!(authorize?: false)
   |> Enum.each(fn blob ->
     for {name, %{"status" => "complete"}} <- blob.ash_storage["analyzers"] || %{} do
       {:ok, _} = AshStorage.Operations.run_analyzer(blob, name, authorize?: false)
     end
   end)
   ```

4. Rename a field of the blob resource named `analysis`, such as a
   calculation over `analyzers` an earlier version of this guide suggested.

## Variant digests are computed differently

What changed:

- A variant's digest, stored in `variant_digest`, is `"v1:"` and 16 hex
  digits computed from the variant's name, its options and a new `version`
  option. Before, it was 16 hex digits over the module and the options as
  `:erlang.term_to_binary/1` encoded them, which differed between modules
  and between OTP releases.
- `variant` takes `version`, an integer or a string, to change the digest
  when the module changes what it makes from the same options.
- A variant's options and `version` may hold only atoms, strings, numbers,
  and tuples, lists and maps of them. A function, pid, reference, port or
  struct in them is a compile error naming the variant.
- Two attachments that hold one blob and declare a variant with the same
  name, options and `version` share one variant row, whatever their modules.

Who this affects: every application with variant rows, and variants whose
options hold structs or functions.

What to do:

1. Replace a struct or function in a variant's options with plain data the
   module turns into what it needs.
2. Rewrite the digests of the variant rows you have, once, with the new code
   loaded and after the database migrations of the sections below: the
   module reads the rows through the blob resource's `:read_blobs` action,
   which selects the columns those sections add. It computes each declared
   variant's old digest and its new one, and updates the rows with that name
   and old digest. Where two rows of one source blob get the same new digest
   (the same name and options under different modules, or a variant
   generated again between the deploy and this run), it keeps the row with
   the new digest and purges the other with its file. Pass your blob
   resource and every resource that declares variants with it, and the
   tenant on a multitenant blob resource:

   ```elixir
   defmodule MyApp.Release.VariantDigests do
     require Ash.Query

     def run(blob_resource, hosts, opts \\ []) do
       opts = Keyword.put_new(opts, :authorize?, false)

       for host <- hosts,
           attachment <- AshStorage.Info.attachments(host),
           variant <- attachment.variants || [] do
         new = AshStorage.VariantDefinition.digest(variant)
         rewrite(blob_resource, to_string(variant.name), old_digest(variant), new, opts)
       end

       AshStorage.Operations.purge_marked(blob_resource, opts)
     end

     # The digest before 1.0
     defp old_digest(variant) do
       {module, options} = AshStorage.VariantDefinition.normalize(variant)

       :crypto.hash(:sha256, :erlang.term_to_binary({module, options}))
       |> Base.encode16(case: :lower)
       |> binary_part(0, 16)
     end

     defp rewrite(blob_resource, name, old, new, opts) do
       blob_resource
       |> Ash.Query.filter(variant_name == ^name and variant_digest == ^old)
       |> Ash.read!(Keyword.put(opts, :action, :read_blobs))
       |> Enum.each(fn row ->
         source = row.variant_of_blob_id

         taken? =
           blob_resource
           |> Ash.Query.filter(
             variant_of_blob_id == ^source and variant_name == ^name and
               variant_digest == ^new
           )
           |> Ash.exists?(Keyword.put(opts, :action, :read_blobs))

         {action, attribute, value} =
           if taken?,
             do: {:mark_for_purge, :state, :purging},
             else: {:update_blob, :variant_digest, new}

         row
         |> Ash.Changeset.for_update(action, %{}, opts)
         |> Ash.Changeset.force_change_attribute(attribute, value)
         |> Ash.update!(opts)
       end)
     end
   end
   ```

   ```elixir
   MyApp.Release.VariantDigests.run(MyApp.StorageBlob, [MyApp.Post, MyApp.User])
   ```

   Skipping this step costs only work: a variant whose row keeps its old
   digest is not found, and is missing until something generates it again.
   A `generate: :eager` or `generate: :oban` variant is generated again by
   `AshStorage.Operations.ensure_variant/4`, or when the file is uploaded
   again or the blob is attached to another record; attaching a blob that
   the record already holds through that attachment starts nothing. An
   on-demand variant, served through the application, is generated by the
   first request to its URL. The old row stays until you remove it. The
   same happens to rows the module does not match: those of variants you no
   longer declare, and rows written on an OTP release before 26, whose
   `term_to_binary/1` encoded atoms differently.
   `mix ash_storage.variants.prune` removes such rows with their files (see
   [Variants of an older definition](purging-and-cleanup.md#variants-of-an-older-definition)).
   Run it after this step, never before: until their digests are rewritten,
   every row you have is stale to it.

## Variant rows have a status

What changed:

- Blobs have a private column `variant_status`: on a variant's row,
  `:ready` once its file is stored, and `:pending`, `:processing`,
  `:failed` or `:not_applicable` before or instead; `nil` on a source blob.
  Until a variant row is marked for purge, its `state` is `:stored` when
  it is `:ready` and `:pending` otherwise.
- The public `variants` relationship holds the ready variants only, and the
  URL calculations serve only those. A purge of the source removes every
  variant row, ready or not, with its file, through the new private
  relationship `all_variants`.

Who this affects: every application with a blob table. A blob resource that
declares a relationship named `all_variants` must rename it.

What to do: generate the migration, which adds the column, and mark the
variant rows you have as ready in it, or `variants` will no longer return
them:

```elixir
def up do
  alter table(:storage_blobs) do
    add :variant_status, :text
  end

  execute """
  UPDATE storage_blobs SET variant_status = 'ready' WHERE variant_of_blob_id IS NOT NULL
  """
end
```

Old code writes variant rows without a status, which `variants` then hides:
stop it before you migrate, or run the `UPDATE` again once it has stopped.

## A variant's row is the claim of the call that generates it

What changed:

- A call that generates a variant first inserts its row as `:processing`,
  under the lock on the source blob's row, or takes over a row that is
  `:pending` or whose claim is older than the blob resource's new
  `variant_timeout` (15 minutes by default). It generates with no lock
  held, and marks the row `:ready` if it still holds the claim. Before, each
  call generated and uploaded, and the second insert lost and deleted its
  file.
- A call that finds the variant being generated by another call does not
  generate it a second time. A variant that failed is tried again by a
  request to its URL once `variant_timeout` has passed since the failure
  (see "A variant's URL no longer generates it" below).
- A variant that fails leaves its row `:failed`, with the reason, instead of
  no row, whether the transformation, the upload or the write of the
  finished row failed. A call whose process dies has its claim released:
  the row goes back to `:pending`, and the next call generates the
  variant; on a background job's last attempt it becomes `:failed`, as
  when that attempt fails. Only a release that fails, a node that stops,
  or a row that cannot be written at all leaves it `:processing` until
  `variant_timeout` has passed. An attach of the blob through an attachment that declares the
  variant tries it again at once; attaching a blob that the record already
  holds there starts nothing, and does not.
- An eager variant that another call is generating does not hold up or fail
  the attach; the attach goes on without it.
- Inside a transaction of yours, an attach with eager variants or
  `ensure_variant/4` keeps the source blob's row locked until the
  transaction ends. An attach there takes the lock on the record's row
  before its variants, so that it waits for another attach to the same
  record instead of deadlocking with it. What can still deadlock (Postgres
  reports `40P01`) is `ensure_variant/4` in your transaction, followed in
  that transaction by a write to a record that another call is attaching
  the same blob to. Lock the record's row, or write it, before the call,
  or make the call outside the transaction; the error can also be
  retried.
- The blob resource has a private calculation `variant_due`, and a blob
  resource can no longer declare a field of that name.

Who this affects: applications that read variant URLs while the variant is
generated, show a placeholder for a `nil` URL, or have transforms that run
longer than 15 minutes.

What to do: set `variant_timeout` in the `blob` section above the time your
slowest transform takes, and treat a `nil` variant URL as "not ready yet".

## One job per variant, on the trigger `:generate_variant`

What changed:

- `generate: :oban` variants are generated one job per variant row, by the
  blob resource's new action `:generate_variant`, on an AshOban trigger of
  that name whose `where` is `variant_due`. An attach writes a `:pending`
  row for each such variant, and enqueues its job, in the transaction that
  writes the attachment row. The job runs the variant with the module and
  options its declaration has when the job runs, found through the
  attachment rows that hold the source blob, so options that are atoms or
  tuples reach the transform as they are declared.
- One variant's failure no longer stops the others. A failed attempt puts
  the row back to `:pending` for AshOban to retry; after the trigger's last
  attempt the row stays `:failed`, and the scheduler does not take it up
  again. Without `max_attempts` on the trigger AshOban makes one attempt,
  so a variant's first failure is its last. A row whose variant is no longer declared becomes `:failed`; one
  whose definition no longer accepts the source becomes `:not_applicable`.
- The action `:run_pending_variants`, its trigger, the blob column
  `pending_variants` and the entry `"__pending_variants__"` the library kept
  in a blob's `metadata` are removed. A trigger named `:run_pending_variants`,
  or one that runs that action, does not compile, and the error shows the
  trigger to write instead. A trigger named `:generate_variant` without a
  `where` does not compile either.
- The library no longer writes a blob's `metadata` after the blob is
  created.

Who this affects: every application with `generate: :oban` variants, and
every application with a blob table.

What to do:

1. Before you deploy, let the queue of the `:run_pending_variants` trigger
   drain on the old version. Its worker module goes with the trigger, so
   Oban cannot run a job of it after the upgrade.
2. Replace the trigger, and the queue in your Oban configuration:

   ```elixir
   trigger :generate_variant do
     action :generate_variant
     read_action :read_blobs
     where expr(variant_due)
     scheduler_cron "* * * * *"
     max_attempts 3
   end
   ```

   ```elixir
   config :my_app, Oban,
     queues: [storage_blob_generate_variant: 10]  # was storage_blob_run_pending_variants
   ```

3. Replace the partial index for the variant job's scheduler, if you have
   the one the [Database](database.md#indexes) guide suggested:

   ```elixir
   index [:id],
     name: "storage_blobs_variant_due_index",
     where: "variant_status IN ('pending', 'processing')"
   ```

4. Generate the migration, which drops `pending_variants`, and remove the
   library's entry from `metadata` and the jobs the queue did not run, with
   your worker module's name:

   ```elixir
   def up do
     execute """
     UPDATE storage_blobs SET metadata = metadata - '__pending_variants__'
     WHERE metadata ? '__pending_variants__'
     """

     execute """
     DELETE FROM oban_jobs
     WHERE worker = 'MyApp.StorageBlob.RunPendingVariantsWorker'
       AND state IN ('available', 'scheduled', 'retryable')
     """

     alter table(:storage_blobs) do
       remove :pending_variants
     end
   end
   ```

   Blobs with `pending_variants` still true when the column is dropped lose
   the note of what was pending. Their variants have no row:
   `AshStorage.Operations.ensure_variant/4` generates them, and so does the
   first request to a variant's URL through the application (see "A
   variant's URL no longer generates it" below).

   Old code cannot run against the table without `pending_variants`, so
   stop it before you migrate, or keep the `remove` for a later migration.

## A warning for a host without multitenancy over tenant-scoped storage

What changed: a host resource without a multitenancy strategy, whose blob
resource or attachment resource has one without `global? true`, now gets a
warning when it compiles:

```text
MyApp.Post has no multitenancy, but its storage resources require a tenant:

  * the blob resource MyApp.StorageBlob, with the :attribute strategy

Calls that use rows of these resources must pass a tenant, and fail
without one: attaching, detaching and purging files, loading files and
their URLs, and destroying a record when that reads its attachments or
purges its files. Background jobs get the tenant from the call that
enqueued them.
```

Nothing changes at run time. Such a host works for calls that pass a tenant,
which AshStorage hands on to the blob and attachment resources. A call that
uses a tenant-scoped resource without one fails, for example an attach with
"changesets require a tenant", or, when the attachment resource is
tenant-scoped, destroying a record with a `TenantRequired` error from the
attachment read. A call that uses neither, such as destroying a record without
files when only the blob resource is tenant-scoped, works.

Who this affects: applications with that combination. The warning is an error
from a verifier, so it fails a build that uses `--warnings-as-errors`.

What to do: give the host resource a multitenancy strategy, or make the blob
and attachment resources usable without a tenant with `global? true` in their
`multitenancy` section.

## URL calculations follow the read policies of attachments and blobs

What changed: the URL calculations AshStorage generates, `<name>_url`,
`<name>_urls`, `<name>_<variant>_url` and `<name>_<variant>_urls` on the host
resource and `url` on the attachment resource, are now `authorize?: true`
calculations. They load the attachment rows and blobs behind them with the
reader's authorization, the way a relationship load does. Before, a
calculation was trusted, and its loads ignored the read policies of the
attachment and blob resources: a reader who got `nil` from `Ash.load(post,
:cover)` got the URL from `Ash.load(post, :cover_url)`.

- A row a filter policy hides from the reader gives no URL: `nil` for a
  `_url` calculation; for a `_urls` calculation, the attachment is left out,
  or its entry is `nil` when only its blob is hidden.
- A read policy that refuses without a filter, such as
  `actor_attribute_equals/2`, makes the whole read fail with
  `Ash.Error.Forbidden`, as it does for a relationship load.
- A blob or attachment resource without any read policy that applies to the
  reader refuses the read; with only the `AshStorage.Checks.AshStorageInteraction`
  bypass, readers get `Ash.Error.Forbidden` for URLs as for relationships.
- Variants generated on demand for a URL are still created as one of the
  library's calls.

Ash 3.37.0 added `authorize?` on calculations, so AshStorage now requires Ash
3.37 or later.

Who this affects: applications with read policies on their attachment or blob
resources that relied on URLs being returned anyway, and applications on an
Ash older than 3.37.

What to do: to give whoever can read a host record its URLs, allow reads of
the rows through the host with `accessing_from`:

```elixir
# blob resource
policies do
  bypass AshStorage.Checks.AshStorageInteraction do
    authorize_if always()
  end

  policy action_type(:read) do
    authorize_if accessing_from(MyApp.StorageAttachment, :blob)
    authorize_if accessing_from(MyApp.StorageBlob, :variants)
  end
end

# attachment resource
policies do
  bypass AshStorage.Checks.AshStorageInteraction do
    authorize_if always()
  end

  policy action_type(:read) do
    authorize_if accessing_from(MyApp.Post, :cover)
  end
end
```

Use filter policies rather than checks that cannot be turned into a filter
where a reader should get `nil` instead of an error. See
[Authorization and multitenancy](authorization.md#reads).

## Destroying a record no longer depends on the attachment's foreign key rule

What changed: a host record's `dependent: :purge` and `dependent: :detach`
attachments are now removed before the record is deleted, in the same
transaction. Before, they were removed after it. On Postgres that order made
the destroy depend on the `ON DELETE` rule of the attachment's foreign key to
its owner:

| Owner foreign key | Before | Now |
|---|---|---|
| `NO ACTION` (what a generated migration has by default), `RESTRICT` | the destroy fails: "would leave records behind" | the destroy succeeds |
| `CASCADE` | the destroy fails: "Attempted to update stale record" | the destroy succeeds |
| `SET NULL` | the destroy succeeds | the destroy succeeds |

A destroy that fails still removes nothing: the rows come back with the
rollback, and files are deleted only after the transaction, when it
succeeded. An asynchronous purge marks the blob and enqueues its job in the
same transaction, so a rollback takes both with it.

With `dependent: false` AshStorage removes nothing, and the foreign key rule
decides, as before:

| Owner foreign key | Destroying a record with a `dependent: false` attachment |
|---|---|
| `NO ACTION`, `RESTRICT` | fails while the attachment row exists |
| `CASCADE` | removes the attachment row; the blob and its file stay |
| `SET NULL` | keeps the attachment row without an owner; the blob and its file stay |

On a data layer without transactions, such as ETS, a destroy that fails after
the attachments were removed now leaves the record without them. With
`dependent: :purge` the blob row is gone too, while its file stays in the
service with no row pointing at it, since files are deleted only when the
destroy succeeds. Before, the opposite could happen: the record gone and its
attachments left.

Who this affects: applications on Postgres whose attachment resource has
`belongs_to_resource` and an owner foreign key other than `SET NULL`; their
destroys failed before.

What to do: nothing. A `references` block that sets `on_delete: :nilify` on
the attachment's owner reference only to make destroys work is no longer
needed. For `dependent: false` attachments, pick the rule that matches what
should happen to their rows.

## Blob and attachment resources no longer claim the primary actions

This affects every blob and attachment resource, and the policies on them.

What changed: the library no longer generates the primary create, read and
destroy on blob and attachment resources, so you can declare your own. It
calls only the actions it generates, and none of them is primary:

| Resource | Before | Now |
|---|---|---|
| Blob | `:create` (primary) | `:create_blob` |
| Blob | `:read` (primary, keyset pagination required) | `:read_blobs` (keyset pagination optional) |
| Blob | `:destroy` (primary) | `:destroy_blob` |
| Blob | `:update_metadata` | `:update_blob` |
| Attachment | `:create` (primary) | `:create_attachment` |
| Attachment | `:read` (primary) | `:read_attachments` |
| Attachment | `:destroy` (primary) | `:destroy_attachment` |

The other blob actions keep their names: `:mark_for_purge`,
`:complete_analysis`, `:create_variant`, `:run_pending_analyzers` and
`:purge_blob`. `:run_pending_variants` is replaced by `:generate_variant`
(see
[One job per variant, on the trigger `:generate_variant`](#one-job-per-variant-on-the-trigger-generate_variant)).

- When a blob or attachment resource declares no primary read, AshStorage adds
  a primary `:read` with the pagination of `defaults [:read]`.
  `Ash.read!(MyApp.StorageBlob)` now returns a list; before, the blob read
  required `page:` and returned a page. `page:` still works. A primary read you
  declare, or `defaults [:read]`, replaces the added one, and the library does
  not call either. A read named `:read` that is not primary, on a resource
  without a primary read, does not compile.
- No primary create or destroy is generated. Declare them if your code calls
  them; to attach and remove files, use `AshStorage.Operations` or the host's
  actions.
- An action you declare under the name of a generated one does not compile:

  ```text
  MyApp.StorageBlob declares the action `:purge_blob`. AshStorage generates an action of that name on a blob resource. Rename yours; resource-level changes, validations, preparations and policies apply to the generated action too.
  ```

- AshOban triggers keep their names and actions. `read_action :read_blobs`
  is recommended: it keeps a trigger working whatever primary read you declare
  later.

Who this affects: code that calls the blob or attachment actions by name, and
policies written for `action(:read)`, `action(:create)` or `action(:destroy)`
on a blob or attachment resource, which no longer match the library's calls.
A policy for `action_type(:read)` covers `:read_blobs`, `:read_attachments`
and the primary read alike.

What to do: write policies on blob and attachment resources with
`action_type/1`, or with the new action names. Replace calls of the old
actions with `AshStorage.Operations`, or declare the primary actions you need.

## AshOban trigger names are a contract, checked when you compile

This affects blob resources with AshOban, and hosts with `analyze: :oban`
analyzers or `generate: :oban` variants.

What changed: AshStorage enqueues its jobs on the triggers named
`:purge_blob` and `:run_pending_analyzers`, as before, and on
`:generate_variant`, which replaces `:run_pending_variants` (see
[One job per variant, on the trigger `:generate_variant`](#one-job-per-variant-on-the-trigger-generate_variant)).
The new `:sweep_blob` runs on the schedule you give it, and AshStorage
enqueues no job on it (see
[Unattached blobs are swept after a grace period](#unattached-blobs-are-swept-after-a-grace-period)).
The names are now documented, and each of these triggers must run the
action of its name. Other triggers on these actions, under other names, are
yours: AshStorage does not enqueue on them.

- A trigger with one of these names that runs another action does not
  compile:

  ```text
  The AshOban trigger `:purge_blob` on MyApp.StorageBlob runs `:touch`. AshStorage enqueues its jobs on the triggers named `:generate_variant`, `:purge_blob` and `:run_pending_analyzers`, and each must run the action of its name. Set `action :purge_blob` on this trigger, or give the trigger another name.
  ```

- The trigger named `:purge_blob` must have a `where`. The `:purge_blob`
  action purges any blob it is given that no attachment row references, so
  without a `where` the trigger's scheduler would purge every unattached
  blob, including blobs kept after a detach and direct uploads not yet
  attached. Such a trigger does not compile:

  ```text
  The AshOban trigger `:purge_blob` on MyApp.StorageBlob has no `where`. The `:purge_blob` action purges any blob it is given that no attachment row references, so without a `where` the trigger's scheduler would purge every unattached blob, not only those awaiting a purge. Add this line to the trigger:

      where expr(state == :purging)
  ```

- The trigger named `:sweep_blob` must have a `where` too, `sweepable`;
  without it its scheduler would enqueue a job for every blob. Such a trigger
  does not compile, with a message of the same form.

- A `dependent: :purge` destroy leaves the files to a job only when the blob
  resource has a trigger named `:purge_blob`; otherwise it purges at once.
  Before, any blob resource with the AshOban extension made it asynchronous,
  and without a trigger named `:purge_blob` the destroy failed with an error
  from AshOban and was rolled back.
- A host with an `analyze: :oban` analyzer or a `generate: :oban` variant
  whose blob resource has no trigger of the matching name does not compile.
  Before, the host compiled, with a warning when no trigger ran the action,
  and the attach failed with a `KeyError` from inside AshOban. The error shows
  the trigger to add:

  ```text
  MyApp.Post's attachment :cover_image runs the analyzer MyApp.ImageDimensions with `analyze: :oban`, which needs a background job, but its blob resource MyApp.StorageBlob has no AshOban trigger named `:run_pending_analyzers`. Add one to MyApp.StorageBlob:

      oban do
        triggers do
          trigger :run_pending_analyzers do
            action :run_pending_analyzers
            read_action :read_blobs
            where expr(pending_analyzers == true)
            scheduler_module_name MyApp.StorageBlob.RunPendingAnalyzersScheduler
            worker_module_name MyApp.StorageBlob.RunPendingAnalyzersWorker
          end
        end
      end
  ```

  When the blob resource has a trigger on that action under another name,
  the error names it and asks you to rename it. The check reads the blob
  resource's `oban` section when the host compiles. The `read_action` is
  optional; see
  [above](#blob-and-attachment-resources-no-longer-claim-the-primary-actions)
  for why it is recommended.

Who this affects: blob resources with AshOban but without a trigger named
`:purge_blob`, blob resources with a trigger of one of these names on another
action, a `:purge_blob` or `:sweep_blob` trigger without a `where`, and hosts with `:oban` analyzers or variants whose blob resource lacks
the trigger for them.

What to do: add the trigger or the `where` the error shows, or rename a
trigger that runs one of these actions under another name. For the purge, keep a trigger named
`:purge_blob` to purge in a job, or have none to purge at once.

## Names generated on a host are reserved

This affects host resources, and code that reads the metadata of the host
actions.

What changed:

- The names AshStorage generates on a host for an attachment
  (`attach_<name>`, `detach_<name>`, `purge_<name>`, the relationship
  `<name>`, the URL calculations) are reserved. A host that declares one of them gets an error that names the
  attachment, instead of Ash's error about duplicate names:

  ```text
  MyApp.Post declares the action `:attach_cover_image`, which AshStorage generates for the attachment `:cover_image`. Rename the action or the attachment.
  ```

- The host actions put their results in the record's metadata under the
  attachment's name, like `attach_file/2` and `attach_blob/2`:
  `attach_<name>` sets `:<name>_blob` and `:<name>_attachment` (before
  `:blob` and `:attachment`), `detach_<name>` sets `:<name>_detached` (before
  `:detached_attachments`), and `purge_<name>` sets `:<name>_purged` (before
  `:purged_attachments`). `AshStorage.Operations` returns what it returned
  before.

Who this affects: hosts that declare one of those names, and code that reads
the metadata keys of the host actions directly.

What to do: rename what the error names, and read the new metadata keys.

## Blob and attachment attributes are private

This affects API layers over blob or attachment resources, and actions of
yours that accept their attributes.

What changed: before, every attribute AshStorage generated was public and
writable, including `key`, `service_name`, `service_opts` and the
`pending_*` flags, so an API layer exposed them and any action with a default
accept list could change them. Now:

| Resource | Public, writable | Public, not writable | Private, not writable |
|---|---|---|---|
| Blob | `filename`, `metadata` | `content_type`, `byte_size`, `analysis` | `key`, `checksum`, `service_name`, `ash_storage`, `state`, `pending_analyzers`, `variant_of_blob_id`, `variant_name`, `variant_digest`, `variant_status`, `inserted_at`, `updated_at` |
| Attachment | | `name` | `record_type`, `record_id`, `blob_id`, the `belongs_to_resource` foreign keys, `inserted_at` |

Relationships stay public. The generated actions accept no input; the library
sets the attributes itself. `metadata` is public and writable. It holds what
your code writes to it; the library does not change it afterwards.

- A JSON:API or GraphQL layer over a blob resource shows only `id`,
  `filename`, `metadata`, `content_type`, `byte_size`, the relationships and
  any calculations of yours, and filters and sorts from its clients can use
  only those. Over an attachment resource it shows `id`, `name` and the
  relationships.
- Private attributes are still on the records your code loads, and your code
  can still filter on them with `Ash.Query.filter/2`.
- An action of yours that accepts a now non-writable attribute, such as
  `accept [:key]`, is reported when the resource compiles:

  ```text
  actions -> rekey -> accept:
    Cannot accept `[:key]` because they are not writable
  ```

  It is a warning, which fails a build with `--warnings-as-errors`, and the
  action refuses that input. With `default_accept :*`, an action of yours on
  a blob resource accepts `filename` and `metadata`, and on an attachment
  resource nothing.

Who this affects: applications with an API layer over the blob or attachment
resource, and applications whose actions accept or change those attributes.

What to do: remove the internal attributes from your actions' `accept`
lists. To show a private value through an API on purpose, add a calculation,
for example the blob's checksum:

```elixir
calculations do
  calculate :stored_checksum, :string, expr(checksum), public?: true
end
```

## `pending_purge` becomes `state`; blobs and attachments get timestamps

This affects every application with a blob or attachment table, and the
`:purge_blob` trigger.

What changed: blob rows record where a blob is in its life in `state`, which
replaces the `pending_purge` flag, and blob and attachment rows get
timestamps.

- `state` is `:pending` for a blob that
  `AshStorage.Operations.prepare_direct_upload/3` created, until the attach
  that uses it confirms the upload; `:stored` once the file is in the service;
  `:purging` once a `dependent: :purge` destroy has left the blob to the purge
  job. It defaults to `:stored`.
- Blob rows get `inserted_at` and `updated_at`, attachment rows `inserted_at`,
  unless the resource declares attributes of those names, which it keeps. All
  of these are private.
- A blob that is `:purging` cannot be attached.

Who this affects: everyone with existing blob and attachment tables; and
the `:purge_blob` trigger, whose `where` read `pending_purge`.

What to do: generate the migrations. The generator asks
`Are you renaming storage_blobs.pending_purge? [Yn]`, and its default is yes.
**Answer no**: `state` holds other values than `pending_purge`, so the column
is not to be renamed. Answered no, the generator writes the `add` of `state` and the `remove` of `pending_purge` in one
`alter`. Split that `alter`, and move blobs that await a purge to `:purging`
between the two:

```elixir
def up do
  alter table(:storage_blobs) do
    add(:state, :text, null: false, default: "stored")
    # ... the timestamps, as generated
  end

  execute("UPDATE storage_blobs SET state = 'purging' WHERE pending_purge")

  alter table(:storage_blobs) do
    remove(:pending_purge)
  end
end
```

Use your blob table's name. Without the `UPDATE`, blobs that awaited a purge
become `:stored` blobs no attachment uses: their files stay in the service,
and no job removes them. Existing rows get the time of the migration as their
timestamps.

Change the purge trigger's `where`:

```elixir
trigger :purge_blob do
  action :purge_blob
  where expr(state == :purging)
end
```

## Uniqueness is enforced

This affects every application with blob and attachment tables, and
attachments whose `path` returns a fixed key.

What changed: the blob and attachment resources get identities, and so unique
indexes on Postgres:

| Resource | Identity | Columns |
|---|---|---|
| Blob | `:unique_key` | `service_name`, `key` |
| Blob | `:unique_variant` | `variant_of_blob_id`, `variant_name`, `variant_digest` |
| Attachment | `:unique_single_<name>`, one per `belongs_to_resource` | `<name>_id`, `name`, `single` |
| Attachment, polymorphic | `:unique_single_record` | `record_type`, `record_id`, `name`, `single` |

- A new attachment column, `single`, is `true` on the row of a
  `has_one_attached` and `NULL` on the rows of a `has_many_attached`. `NULL`s
  are distinct, so a record has at most one row under a `has_one_attached`
  name and any number under a `has_many_attached` one.
- A key names one file on a service, within a tenant. Before it uploads under
  a key from an attachment's `path`, AshStorage looks for a blob with that
  service and key in the tenant and refuses the attach with
  `AshStorage.Error.Invalid`, reason `:taken`, before anything is uploaded. So a
  fixed key such as `"avatars/#{user_id}"` works for the first file only.
  `prepare_direct_upload/3` returns the same error. Generated keys are not
  looked up.
- The lookup and the identity are per tenant, but the service's key space is
  shared by every tenant: two tenants can each store a blob under one key,
  and the second upload overwrites the first tenant's file. Under
  multitenancy a `path` has to put the tenant in the key, as the default
  key does.
- Another attach under the same key can still come between the lookup and
  the insert. The blob row is inserted before the upload, so that attach is
  refused with `:taken` too, before anything is uploaded. Inside a
  transaction you opened, the refused insert rolls that transaction back
  instead, with the identity's error on `key`, "is already used by another
  file on this service".
- A variant is generated once per source, name and definition; a second call
  returns the first one's row without generating anything. When two calls
  generate one variant at once outside a transaction, the second deletes its
  upload and returns the first's row, also for the eager variants of an
  attach; inside a transaction you opened, the second fails and its upload
  stays.
- Two attaches to one `has_one_attached` of a record at the same moment: on
  a data layer with row locks each attach takes the lock on the record's
  row, so they replace one another in turn and all succeed; without row
  locks (ETS) at least one succeeds and each of the others fails with
  "already has a file attached under this name" (both inserted a row) or
  "Attempted to update stale record" (it found the other's row and tried to
  replace it), leaving one row. A failed attach removes the blob and the
  file it uploaded. The lock is read through the record's primary read: a
  host without one, or whose primary read needs an argument, gets no lock,
  and its attaches race as they do without row locks. An attach and a
  `dependent` destroy of the same record at the same moment take their locks
  in opposite orders and can deadlock: Postgres aborts one of them, which
  returns an `Ash.Error.Unknown` with "deadlock detected" and can be
  retried.
- On a data layer without unique indexes (ETS, Mnesia), Ash checks the
  identities in a `before_action` hook of every create and update, through
  the resource's primary read. A primary read of yours that hides rows, with
  a filter or a preparation, hides them from that check too. Because of the
  hook, an update action can no longer be atomic there: an update action of
  yours on a blob or attachment resource on ETS or Mnesia needs
  `require_atomic? false`, or it fails with `Ash.Error.Framework.MustBeAtomic`.

Who this affects: everyone with existing tables. A unique index cannot be
created over rows that break it, and existing attachment rows are not marked
`single`. Also update actions of yours on blob and attachment resources on
ETS or Mnesia, and `path` functions that do not put the tenant in the key.

What to do: before you migrate, look for rows the indexes would refuse, and
resolve them. Use your table names:

```sql
SELECT service_name, key, count(*) FROM storage_blobs
GROUP BY 1, 2 HAVING count(*) > 1;

SELECT variant_of_blob_id, variant_name, variant_digest, count(*) FROM storage_blobs
WHERE variant_of_blob_id IS NOT NULL GROUP BY 1, 2, 3 HAVING count(*) > 1;

-- per has_one_attached, here :cover_image on a host with belongs_to_resource :post
SELECT post_id, name, count(*) FROM storage_attachments
WHERE name = 'cover_image' AND post_id IS NOT NULL
GROUP BY 1, 2 HAVING count(*) > 1;
```

Rows with a `NULL` owner are left out: the index treats them as distinct. For
a polymorphic attachment resource, group the last query by `record_type,
record_id, name`. Add the tenant column to each `GROUP BY` under attribute
multitenancy.

Then generate the migrations, and mark the rows of each `has_one_attached`
between the `add` of `single` and the creation of its index, so that the index
protects them:

```elixir
alter table(:storage_attachments) do
  add(:single, :boolean)
end

execute("UPDATE storage_attachments SET single = true WHERE name = 'cover_image'")

create unique_index(:storage_attachments, [:post_id, :name, :single], ...)
```

The migration succeeds without the `UPDATE`: rows not marked are still
replaced correctly, only not protected. When a declaration changes later:

- from `has_one_attached` to `has_many_attached`, the old row keeps
  `single = true`; new rows do not conflict with it. Clear it with
  `UPDATE storage_attachments SET single = NULL WHERE name = 'cover_image'`;
- from `has_many_attached` to `has_one_attached`, the old rows have no
  `single`; the next attach replaces them with one marked row. Run the
  pre-flight query and the `UPDATE` above to protect a record's row before
  that.

Give every `path` that returns a fixed key a unique part, for example
`"avatars/#{user_id}/#{AshStorage.generate_key()}"`, and under multitenancy
the tenant. Add `require_atomic? false` to update actions of yours on blob and
attachment resources on ETS or Mnesia.

## Key types

This affects blob resources whose primary key is not a UUID, polymorphic
hosts whose key is not a string, and hosts over `belongs_to_resource`.

What changed:

- A blob resource needs exactly one primary key attribute, of any name and
  type; the library reads a blob's key by that name. A variant's `variant_of_blob_id`, the attachment's `blob_id` and the
  `blob_id` argument of `detach_<name>` and `purge_<name>` take its type and
  constraints. Before, they were UUIDs, and a blob resource with another key
  could not be attached to.
- A polymorphic attachment resource still stores the host's key as text in
  `record_id`. The relationship from the host now joins on no attribute and
  compares `record_id` with the key cast to text, so on Postgres filters,
  sorts and aggregates over it work for a `uuid` key (before:
  `operator does not exist: uuid = text`), and on ETS an integer key finds
  its files (before: never). A host key of a custom type whose stored text
  differs from what `to_string/1` gives for it is not supported.
- The `blob_id` argument is typed: `Operations.detach/3` and
  `Operations.purge/3` cast a UUID given as a string, and refuse a value that
  is not a valid id with an `Ash.Error.Invalid`.

Who this affects: nobody with UUID keys everywhere, who has nothing to do.
These now fail to compile, each with an error that says what to change:

- a blob resource with no primary key or a composite one;
- a host over a polymorphic attachment resource whose key is not a UUID, an
  integer or a string, for example a decimal;
- a host whose `belongs_to_resource` foreign key has another type than the
  host's key (set `attribute_type:` on the entry), or whose key is not named
  `:id` (use a polymorphic attachment resource for it):

  ```text
  MyApp.StorageAttachment refers to MyApp.Post through `belongs_to_resource :post`, whose foreign key :post_id is of type :uuid, but MyApp.Post's primary key :id is of type :integer. Set `attribute_type: :integer` on that `belongs_to_resource`.
  ```

What to do: for a blob resource keyed by something other than a UUID, generate
the migrations: `blob_id` and `variant_of_blob_id` change type. Fix what a
compile error names.

## The checksum says which algorithm it is

This affects code that reads a blob's `checksum`.

What changed: a blob's `checksum` is stored as `"<algorithm>:<base64>"`:
`"md5:<base64>"` for what the library computes, or `"sha256:<base64>"` when a
service's upload returns one. The algorithm the library computed did not
change with the tag; a later change makes it a SHA-256, see "New blobs
carry a SHA-256 checksum". The tag is there so that a stronger algorithm
can be added without guessing what an existing value is.

- A value without a tag, as every row written before has, is read as an MD5
  and verified as before. Existing rows need no migration.
- `""` is stored as `NULL`.
- `prepare_direct_upload/3`'s `:checksum` takes a bare base64 MD5, as before,
  or `"md5:<base64>"`. A declared `"sha256:<base64>"` cannot be confirmed
  against the service, which reports an MD5, so `prepare_direct_upload/3`
  refuses it with an `Ash.Error.Changes.InvalidArgument` on `:checksum`
  before the client uploads.
- A value with an unknown tag fails a download with
  `AshStorage.Error.Invalid`, the reason `:unknown_checksum_algorithm`.

Who this affects: code that reads `blob.checksum` as a bare base64 MD5, for
example to compare it with a client's value.

What to do: strip the `md5:` prefix where you compare. To make existing rows
look like new ones, optionally run, with your table's name:

```sql
UPDATE storage_blobs SET checksum = NULL WHERE checksum = '';

UPDATE storage_blobs SET checksum = 'md5:' || checksum
WHERE checksum IS NOT NULL AND position(':' in checksum) = 0;
```

## Cascading blob references are refused

This affects blob and attachment resources on AshPostgres with a
`references` block.

What changed: a blob resource that sets `on_delete: :delete` or `:nilify` on
`reference :source_blob`, or an attachment resource that sets either on
`reference :blob`, no longer compiles. Those rules would delete or orphan rows
behind AshStorage, which removes a blob's attachment rows and variants itself
before the blob, and would leave their files in the service.

Who this affects: resources that set either option on either reference, and
databases whose foreign keys from a variant to its source or from an
attachment to its blob were written by hand with `ON DELETE CASCADE` or
`SET NULL`, which no resource declares and no generator sees.

What to do: remove the option. For a foreign key written by hand, put it back
to the default rule, with your table's name:

```sql
ALTER TABLE storage_blobs DROP CONSTRAINT storage_blobs_variant_of_blob_id_fkey;

ALTER TABLE storage_blobs ADD CONSTRAINT storage_blobs_variant_of_blob_id_fkey
  FOREIGN KEY (variant_of_blob_id) REFERENCES storage_blobs (id);
```

See [Database](database.md#deletion-rules) for the deletion rules and the
indexes to add.

## Files are uploaded before the action's transaction

This affects `attach_file/2`, `attach_blob/2` and `Operations.attach/4`.

What changed: an attach creates its blob row `:pending`, uploads the file
and makes the row `:stored`, or confirms a direct upload, and then runs the
eager analyzers, all before the action's transaction, so that no
transaction stays open while the service works. Before, all of it ran in a
`before_action` hook, inside the transaction.

- A `path` function and the analyzers run before the action's
  `before_action` hooks, and no longer see what those hooks change on the
  changeset.
- A blob row exists before the record is written. When the action fails,
  the upload included, the blob the attach created is purged again at once,
  with whatever the service stored, also where a `:purge_blob` trigger would
  leave other purges to the job. If that file cannot be deleted either, the
  blob stays `:purging`, and a fixed key stays taken, until
  `AshStorage.Operations.purge_marked/2` or the job purges it. A blob from a
  direct upload stays `:stored` and unattached, and can be attached again.
- A key that another file takes between the lookup and the insert is
  refused with `AshStorage.Error.Invalid`, reason `:taken`, and nothing is
  uploaded; before, the attach failed with the identity's error after it had
  overwritten the other file
  ([ash_storage#72](https://github.com/ash-project/ash_storage/issues/72)).
- Inside a transaction you opened, the upload still happens inside it. If
  the attach fails in its own hooks, it deletes the file before it returns
  the error; if you roll the transaction back, the file stays in the
  service.
- `prepare_direct_upload/3` leaves no blob row when the service refuses to
  sign the upload; it writes the row only once the service has returned a
  target (see "A direct upload declares its size").

Who this affects: `path` functions and analyzers that read what a
`before_action` hook of the action sets; code that counts or reads blob rows
while an attach runs; applications that attach inside their own
transactions and roll them back.

What to do: set what a `path` function or an analyzer needs in the body of a
`change` of the action, which runs when the changeset is built, not in a
`before_action` hook. Attach outside your own transactions where you can.

## Eager variants are generated before the record is written

This affects attachments with `generate: :eager` variants.

What changed: an attach generates the eager variants after the eager
analyzers, before the action's transaction, for an upload and for a direct
upload. Before, they were generated after the record was written, inside the
transaction.

- Variant rows and files exist before the record is written. A failing
  variant still fails the attach; an uploaded file is then removed with the
  variants made so far, and a direct upload keeps them, to be attached
  again.
- A variant that another call generates at the same moment is left to that
  call, and the attach goes on without it, instead of failing; see the
  section on variant claims above.
- Inside a transaction you opened, the variants are generated in it, as
  before, after the attach locked the record's row.

Who this affects: code that reads blob rows while an attach runs and does
not expect variant rows before the record exists.

What to do: nothing, unless such code needs to skip the variants of a blob
that is not attached yet.

## Unattached blobs are swept after a grace period

This affects every blob resource, and `AshStorage.Operations.detach/3`.

What changed: `AshStorage.Operations.sweep/2` purges blobs that no
attachment row references once their `updated_at` is older than the blob
resource's new `grace_period` option, `{48, :hour}` by default. Before,
nothing removed such blobs: a detached blob, a direct upload that was never
attached, or the blob of a direct upload whose attach failed stayed in the
table and its file in the service.

- `detach` removes the attachment row and stamps the blob's `updated_at`.
  The blob and its file are kept for the grace period, and then purged by
  the sweep. The sweep runs only when the application schedules it; until
  then, a detached blob stays as it did before.
- The sweep first purges the blobs already marked `:purging`, then marks
  the unattached ones and purges them, or leaves them to the `:purge_blob`
  trigger's job where there is one. Variants go with their source blob.
- Blob resources get an update action `:sweep_blob`, which marks one blob if
  it still qualifies when it runs, and a private calculation `sweepable`,
  which says whether a blob qualifies. Both names are generated: a blob
  resource that declares an action or calculation of either name no longer
  compiles.

Who this affects: blob resources with an action or calculation named
`:sweep_blob` or `sweepable`; applications that detach a blob and attach it
again later than the grace period; applications that read old unattached
blobs.

What to do: rename an action or calculation of either name. Raise
`grace_period` where a blob may stay unattached longer on purpose. Nothing
needs to be added to a resource; to run the sweep, call
`AshStorage.Operations.sweep/2` on a schedule, or add an AshOban trigger
named `:sweep_blob` to the blob resource:

```elixir
trigger :sweep_blob do
  action :sweep_blob
  read_action :read_blobs
  where expr(sweepable)
  scheduler_cron "0 * * * *"
end
```

## `attach_blob/2` takes a signed blob id

What changed: the argument of `AshStorage.Changes.Builtins.attach_blob/2`
holds a signed blob id, a string, instead of a blob's key. A direct upload
returns one as `:signed_blob_id`, and `AshStorage.Operations.sign_blob_id/4`
signs one for a blob that exists. The id is signed for the host resource and
the attachment, in the tenant of the call, and with `bind_actor?: true` for
its actor, and it expires after a day by default and never after the blob
resource's grace period. A blob's key in the argument is refused. Before,
anyone allowed to run the action could attach any blob whose key they knew,
another record's file included
([ash_storage#67](https://github.com/ash-project/ash_storage/issues/67)).

Signing needs a secret: the blob resource's new `signing_secret` option.
`prepare_direct_upload/3` and `sign_blob_id/4` raise without one, as does an
action given an id; when the resource compiles, an action with
`attach_blob/2` on a host whose blob resource has none is reported, and so
is an `attach_blob/2` argument that is not a string.

The errors change too. An id that cannot be used, a blob that does not exist,
is a variant or is marked for purge included, fails the action with
`Ash.Error.Invalid` holding an `Ash.Error.Changes.InvalidArgument` on the
argument, "is not a valid signed blob id"; an expired id with "is an expired
signed blob id". Before, an unknown blob was an `Ash.Error.Unknown` with
`:blob_not_found`.

Who this affects: every application with direct uploads, its clients, and
API schemas built from the action, where the argument's type changes from a
UUID (or the blob key's type) to a string; code that attached a blob by its
key on the server; code that matched `Ash.Error.Unknown` or `:blob_not_found`.

What to do:

1. Add a `signing_secret` to the blob resource, read from your configuration:

   ```elixir
   blob do
     signing_secret fn -> Application.fetch_env!(:my_app, :blob_signing_secret) end
   end
   ```

2. Declare the argument of each `attach_blob/2` as a string:

   ```elixir
   # before
   argument :cover_image_blob_id, :uuid, allow_nil?: true
   # after
   argument :cover_image_signed_id, :string, allow_nil?: true
   ```

3. Send the client `:signed_blob_id` from `prepare_direct_upload/3` instead of
   the blob's key, and have it post that back.
4. Where server code attached a blob by its key, sign an id for it with
   `AshStorage.Operations.sign_blob_id/4` and pass that.
5. Match `Ash.Error.Invalid` and the argument's `InvalidArgument` where you
   matched `:blob_not_found`.
6. Prepare the upload in the tenant the attach runs in. The id is signed for
   the tenant of `prepare_direct_upload/3` and refused in any other. A blob
   resource without multitenancy under a host with a tenant could prepare
   without one until now; such an attach is now refused as "is not a valid
   signed blob id", and the reason, that the tenant does not match, is only
   in the debug log.
7. Uploads in flight when you deploy hold a blob's key and no signed id, and
   their attach is refused: those clients have to prepare the upload again.
8. Expect the attach to have a day after the upload is prepared by default,
   where it had the whole grace period before (48 hours by default). Pass
   `:expires_in` to `prepare_direct_upload/3` to lengthen it, up to the blob
   resource's grace period.

## `prepare_direct_upload/3` returns a struct

What changed: `AshStorage.Operations.prepare_direct_upload/3` returns
`{:ok, %AshStorage.DirectUpload{}}` instead of the service's map with the blob
put in it. The struct has `:signed_blob_id`, `:signed_blob_id_expires_at`,
`:url`, `:method` (`:put` when the service names none), `:headers` and
`:fields` (both maps, empty when the service sends none) and `:expires_at`
(when the signed URL stops accepting the upload, or `nil`). It has no
`:blob`, and keys a service returns beyond these are not in it. Before,
`:fields` was a list of pairs for an S3 presigned POST.

Who this affects: code that read `:blob` from the result, matched it as a
plain map with keys it no longer has, or read `:fields` as a list.

What to do: hand the struct, or the fields you need, to the client; it
encodes to JSON as it is. Where server code needs the blob row, take it
from the attach: once the action with `attach_blob/2` has attached the
upload, load the attachment with its blob. `AshStorage.Operations.blob_url/2`
gives its URL. Read `:fields` as a map. A service of your own sets
`:expires_at` in the target it returns, for the struct to carry (see "A
direct upload takes a request and returns a target").

## Services are declared on the blob resource and named on the host

What changed: a host no longer defines its storage service. The blob
resource declares its services, each with a name, in a new `services`
section, and a host's `service`, and an attachment's `service:`, is one of
those names. `AshStorage.Info.service_for_attachment/2` returns
`{:ok, name}` instead of `{:ok, {module, options}}`. A name the blob
resource does not declare is reported when the host compiles, with the names
it does declare, and a `{module, options}` tuple given to a host no longer
compiles.

Who this affects: every host resource.

What to do: move each service tuple to the blob resource under a name, and
name it on the host:

```elixir
# before: the host
storage do
  service {AshStorage.Service.S3, bucket: "uploads", region: "eu-west-1"}
  blob_resource MyApp.Storage.Blob
  attachment_resource MyApp.Storage.Attachment

  has_one_attached :avatar, service: {AshStorage.Service.Disk, root: "priv/avatars"}
end
```

```elixir
# after: the blob resource
services do
  service :primary, {AshStorage.Service.S3, bucket: "uploads", region: "eu-west-1"}
  service :avatars, {AshStorage.Service.Disk, root: "priv/avatars"}
end

# after: the host
storage do
  service :primary
  attachment_resource MyApp.Storage.Attachment

  has_one_attached :avatar, service: :avatars
end
```

Hosts that gave the same tuple can share one name. Give two places in one
bucket two names only if they never hold the same key: the uniqueness of
`[:service_name, :key]` holds per name, not per bucket. A Mirror names its
children, see "Mirror names its children" below. A host with
no service anywhere still fails at its first upload, with
`AshStorage.Error.UnknownService` and the reason `:not_configured`.

## The `service` override in a host's configuration is removed

What changed: `config :my_app, MyApp.Post, storage: [service: ...]`, and its
per-attachment form `storage: [has_one_attached: [avatar: [service: ...]]]`,
are no longer read. Services are defined in the blob resource's
configuration instead, by name. A definition there replaces the one in the
DSL, and it is read each time the service is used, so `config/runtime.exs`
works. A name may be declared without a definition when the blob resource
has an `otp_app`; `AshStorage.Services.validate!/1` reports a name that is
defined nowhere.

Who this affects: applications that set the service of a host in their
configuration, such as `AshStorage.Service.Test` in `config/test.exs`.

What to do: put `otp_app` on the blob resource and define the names there:

```elixir
# before
config :my_app, MyApp.Post,
  storage: [service: {AshStorage.Service.Test, []}]

config :my_app, MyApp.Post,
  storage: [has_one_attached: [avatar: [service: {AshStorage.Service.Test, []}]]]
```

```elixir
# after
config :my_app, MyApp.Storage.Blob,
  services: [
    primary: {AshStorage.Service.Test, []},
    avatars: {AshStorage.Service.Test, []}
  ]
```

A definition in configuration is for every host that names it. Where hosts
on one blob resource needed different services in one environment, give
them different names. `otp_app` on a host is no longer needed for its
service.

## A blob's row names its service

What changed: a blob's `service_name` holds the name of its service, as the
blob resource declares it, as text (`"primary"`), instead of the module
(`AshStorage.Service.S3`). Every operation on an existing blob, its URL, a
download, analysis, a variant, the confirmation of a direct upload and a
purge, uses the service of that name as it is defined then, not the service
the host names now and not options stored on the row. The `service_opts`
attribute and the `parsed_service_opts` calculation are removed. A variant
is uploaded through its source blob's service, and its row names that
service. A row whose name the blob resource
does not declare fails each operation with `AshStorage.Error.UnknownService`;
no atom is made from the text on a row. The `service_opts_fields/0` callback
of `AshStorage.Service` is removed.

Who this affects: every application with blobs stored by an earlier
version, and custom services that implement `service_opts_fields/0`.

What to do: give every row the name of the service that holds its file, in
the migration that removes `service_opts`.

**This upgrade cannot be rolled out one node at a time.** The old version
reads a module from `service_name` and selects `service_opts`; the new
version reads a registered name and has no `service_opts`. Whichever runs
against rows of the other shape fails: the old version cannot load a blob
at all once the column is gone, and the new version answers every operation
on a row that still holds a module with `AshStorage.Error.UnknownService`.
Stop the old version, run the migration, start the new one.

What survives the upgrade untouched: jobs that are already enqueued (they
carry the blob's key, nothing about its service), signed blob ids and signed
URLs, and direct uploads that were prepared and not yet attached (their
pending rows are updated like the others).

**1. Find what your rows use.** Each blob holds the module that stored it
and some of that module's options (`storage_blobs` stands for your blob
table):

```sql
SELECT service_name, service_opts, count(*) AS blobs
FROM storage_blobs
GROUP BY service_name, service_opts
ORDER BY blobs DESC;
```

```
 service_name                     | service_opts                                | blobs
 Elixir.AshStorage.Service.S3     | {"bucket": "acme", "region": "eu-west-1"}   | 48211
 Elixir.AshStorage.Service.S3     | {"bucket": "acme-archive", "region": "…"}   |  1200
 Elixir.AshStorage.Service.Disk   | {"root": "priv/storage"}                    |    37
 Elixir.AshStorage.Service.Mirror | {}                                          |     5
```

Variants are rows of the same table and are counted with their sources.

Rows of `AshStorage.Service.Mirror` hold `{}`, and so do rows of a custom
service that kept no options. When one such line stands for more than one
place, two Mirrors or two places behind one module, the attachment that
holds a blob tells them apart, by the record type of its host and its name
(`storage_attachments` stands for your attachment table; a variant is
counted with its source):

```sql
SELECT b.service_name, a.record_type, a.name AS attachment, count(*) AS blobs
FROM storage_blobs b
JOIN storage_attachments a ON a.blob_id = coalesce(b.variant_of_blob_id, b.id)
WHERE b.service_opts = '{}'::jsonb
GROUP BY b.service_name, a.record_type, a.name
ORDER BY blobs DESC;
```

An attachment resource with a `belongs_to_resource` for its hosts has a
foreign key per host instead of `record_type`: group by which of them is
set. A blob that no attachment holds, such as a direct upload that was
never attached or a stored file whose attach failed, is not listed there;
see step 4 for its rows.

**2. Give every line a name.** Each line is one place files were written
to, and needs one entry in the blob resource's `services` that reaches that
place: the same bucket and prefix, the same root. A place that no attachment
writes to any more still needs its entry for as long as its blobs exist.
Rows of `AshStorage.Service.Mirror` hold nothing about their children; map
them to the Mirror entry whose primary holds their files. Rows written
through a module that wraps `AshStorage.Service.S3`, as the static
credentials recipe of earlier versions did, name that module; map them as
any other line, to an `AshStorage.Service.S3` entry with the same bucket.

**3. Generate the migration.** With the services declared and the hosts
naming them, `mix ash.codegen name_services` generates a migration that
removes `service_opts`. It does not touch `service_name`: the column is text
already.

**4. Put the updates before the removal.** In the generated `up`, above the
`alter table`:

```elixir
execute("""
UPDATE storage_blobs SET service_name = 'primary'
WHERE service_name = 'Elixir.AshStorage.Service.S3'
  AND service_opts = '{"bucket": "acme", "region": "eu-west-1"}'::jsonb
""")

execute("""
UPDATE storage_blobs SET service_name = 'local'
WHERE service_name = 'Elixir.AshStorage.Service.Disk'
""")

# a line that the second query splits, by attachment
execute("""
UPDATE storage_blobs SET service_name = 'mirrored_documents'
WHERE service_name = 'Elixir.AshStorage.Service.Mirror'
  AND coalesce(variant_of_blob_id, id) IN
    (SELECT blob_id FROM storage_attachments
     WHERE record_type = 'post' AND name = 'documents')
""")

# the rows of that line that no attachment holds
execute("""
UPDATE storage_blobs SET service_name = 'mirrored_documents'
WHERE service_name = 'Elixir.AshStorage.Service.Mirror'
  AND coalesce(variant_of_blob_id, id) NOT IN
    (SELECT blob_id FROM storage_attachments)
""")

# one UPDATE for each line of step 1, then:
execute("""
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM storage_blobs WHERE service_name LIKE 'Elixir.%') THEN
    RAISE EXCEPTION 'some blobs still name a module instead of a registered service';
  END IF;
END
$$;
""")

alter table(:storage_blobs) do
  remove :service_opts
end
```

A line that the second query of step 1 splits gets one `UPDATE` for each
attachment, as the Mirror line above. Copy `service_opts` from the query's
output, or match on part of it with `service_opts @> '{"bucket": "acme"}'`.

The `UPDATE`s by attachment do not reach a blob that no attachment holds,
nor its variant rows, and the guard then refuses the migration. Nothing on
such a row tells which place holds its file. Give them the name of any
service the line stands for, as the last `UPDATE` above does: the sweep
removes an unattached blob after the grace period, and a file under
another of the places stays there. Or delete those rows before the
migration, and their files with them if you know where they are.

If two lines held different files under one key, they cannot share a
name: the unique index on `service_name` and `key` refuses the second
`UPDATE`. The generated `down` adds the column
back empty; it cannot restore what the rows held, so keep a backup until the
new version has run.

The guard finds rows that still name a module, not a name that was
misspelt. Before you start the new version, list the names the rows hold
and compare them with the blob resource's `services`; a name it does not
declare fails each operation on its rows with
`AshStorage.Error.UnknownService`:

```sql
SELECT DISTINCT service_name FROM storage_blobs ORDER BY service_name;
```

**5. Check at boot.** Call `AshStorage.Services.validate!(MyApp.Storage.Blob)`
when the application starts. It fails if a declared name has no definition.

**Without SQL.** On Mnesia the rows hold the same text, and the new version
reads them. Rewrite them once after the upgrade:

```elixir
names = %{"Elixir.AshStorage.Service.Disk" => "local"}

MyApp.Storage.Blob
|> Ash.read!(action: :read_blobs, authorize?: false)
|> Enum.each(fn blob ->
  if name = names[blob.service_name] do
    Ash.Seed.update!(blob, %{service_name: name})
  end
end)
```

The new version does not load `service_opts`, so this tells rows apart by
module only: it does not cover one module that stored files in more than one
place.

A custom service drops `service_opts_fields/0`. To move files to
another place, declare a new name for it and point the hosts there; blobs
already stored keep the name of the place that holds their files. Changing
the definition of a name changes where all of its blobs are looked for.

## Mirror names its children

What changed: `AshStorage.Service.Mirror` takes the names of registered
services, `primary:` and `mirrors:`, instead of `services:` with a list of
`{module, options}` tuples, and the `:mirrors` option on another service's
options is removed. Each child is resolved by its name on every call, so a
child defined in the configuration is the one the configuration gives, and
a child with `:tenant_opts` gets the same tenant as the Mirror. A child that
is not declared, the Mirror itself, another Mirror, or a child named twice
is reported when the resource compiles, or by
`AshStorage.Services.validate!/1` for a Mirror in the configuration. A child
that still resolves to a Mirror when the Mirror is used, through the
configuration, fails the call with `AshStorage.Error.Invalid` before any
child is called. `delete/2` now goes to every child and returns the first
error after trying them all, and Mirror reads `head/2` and `stream/3`
from the first child that has the file.

Who this affects: applications that use `AshStorage.Service.Mirror` or the
`:mirrors` option.

What to do: declare each child as a service, and name them:

```elixir
# before
services do
  service :durable,
          {AshStorage.Service.Mirror,
           services: [
             {AshStorage.Service.S3, bucket: "primary"},
             {AshStorage.Service.S3, bucket: "backup", region: "eu-west-1"}
           ]}

  service :photos,
          {AshStorage.Service.S3,
           bucket: "photos", mirrors: [{AshStorage.Service.Disk, root: "priv/photos"}]}
end
```

```elixir
# after
services do
  service :primary, {AshStorage.Service.S3, bucket: "primary"}
  service :backup, {AshStorage.Service.S3, bucket: "backup", region: "eu-west-1"}
  service :durable, {AshStorage.Service.Mirror, primary: :primary, mirrors: [:backup]}

  service :photos_s3, {AshStorage.Service.S3, bucket: "photos"}
  service :photos_disk, {AshStorage.Service.Disk, root: "priv/photos"}
  service :photos, {AshStorage.Service.Mirror, primary: :photos_s3, mirrors: [:photos_disk]}
end
```

Blob rows keep the Mirror's name, so they need no change. A host may name a
child too, and then writes to that service alone.

A `:mirrors` or `:services` option left on a service that is not a Mirror
is reported, when the resource compiles for a definition in its `services`
section and by `AshStorage.Services.validate!/1` for one in the
configuration, since nothing would copy the files: move the copies to a
Mirror as above.

## New blobs carry a SHA-256 checksum

What changed: the checksum the library stores for a file it uploads, from
an attach, a file argument or a variant, is the SHA-256 of the bytes it was
given, `"sha256:<base64>"`, instead of the MD5. A download is verified
against it after the bytes arrive. The service checks the upload in
transit with the algorithm it supports; see "A service verifies an
upload in transit".

| | Before | After |
|---|---|---|
| a file the library uploads | `"md5:<base64>"` | `"sha256:<base64>"` |
| a direct upload | the declared MD5, else the service's | unchanged |
| rows written before | verified with their MD5 | unchanged |

A service stores a checksum on its blobs only if it grants the new
`:logical_checksum` capability. The bundled services grant it, and a Mirror
grants it when every child does. For a service that does not, the blob's
row holds no checksum: not after an upload, not after the confirmation of
a direct upload (a declared checksum is still checked against the service
there), and not for the blob's variants; its downloads are not verified by
the library.

Who this affects: code that reads `blob.checksum` and expects an MD5, for
example to compare it with a client's value; custom services, which store
no checksum on their blobs until they grant `:logical_checksum`.

What to do: read the tag before comparing, and compare a `sha256:` value
with a SHA-256. Existing rows are left as they are. In a custom service
that stores the bytes it is given, grant the capability:

```elixir
# before
def capabilities(_context), do: []

# after
def capabilities(_context), do: [:logical_checksum]
```

## S3 requests carry the key percent-encoded

What changed: `AshStorage.Service.S3` percent-encodes the key in every
request path and URL it builds. Before, it sent the key as it was, and the
server stored the file under another name: the key cut at its first `?` or
`#`, then percent-decoded. A key with `%XX`, `?` or `#` now names the
object of that exact name, so a file stored under it before is not found.

| Key on the row | Object the file was stored as |
| --- | --- |
| `a%41b` | `aAb` |
| `a%2Fb` | `a/b` |
| `q?x=1` | `q` |
| `h#x` | `h` |

Keys with a space or a `+`, keys of only the characters
`AshStorage.Key.validate/1` allows, and keys the library generates are
not affected. This was observed on an S3-compatible server, not on AWS.

Who this affects: applications on S3 with rows from before keys were
validated, where a `path` function or the service's `:prefix` put `%`, `?`
or `#` into the name of an object.

What to do: before the upgrade, find the blob rows whose `key` matches
`key ~ '[%?#]'` and whose `service_name` is one of your S3 services, and
set each `key` to the name of its object by the rule above. Two keys that
differ only after a `?` or `#` were one object, which holds the file
written last; only one of those rows has its file. Under a `:prefix` that
holds `%XX`, every object was stored under the decoded prefix: set
`:prefix` to that form. Under a `:prefix` with `?` or `#`, every file was
written to one object.

## Attached files have a size limit

What changed: an attachment takes files of at most 50 MB unless it
declares `max_size` (#119). Before, it took a file of any size. A larger
file is refused before it reaches the service, and no blob row is
written. The refusal is an `Ash.Error.Changes.InvalidArgument` on the
argument the file came in (`:io` for `attach_<name>` and
`AshStorage.Operations.attach/4`), with the message
`"must be at most %{max} bytes"` and `vars` that hold `rule: :max_size`,
the limit `max` and the file's `byte_size`. A file with a path, such as a
`Plug.Upload`, is refused by its size on disk before it is read. A stored
blob attached by its signed id is held to the limit of the attachment it
comes to. A direct upload is held to the limit by the size it declares
(see "A direct upload declares its size").

Who this affects: applications that attach files larger than 50 MB.

What to do: declare the limit on each attachment that takes larger
files, or set the default for all of them. A size is a number of bytes,
`{amount, unit}` with `:byte`, `:kilobyte`, `:megabyte` or `:gigabyte` in
steps of 1,000, or `:infinity`. The configuration is read each time a
file is checked, so `config/runtime.exs` can set it.

```elixir
# before
has_one_attached :recording

# after
has_one_attached :recording, max_size: {2, :gigabyte}
```

```elixir
# or, for every attachment without max_size
config :ash_storage, default_max_size: {200, :megabyte}
```

`AshStorage.Info.max_size/1` gives an attachment's limit in bytes, for a
form that checks the size before it sends the file.

## A direct upload declares its size

What changed in `AshStorage.Operations.prepare_direct_upload/3` (#80):

- `:byte_size` is required, the exact size of the file in bytes. Without
  it the result is `{:error, %Ash.Error.Changes.InvalidArgument{field:
  :byte_size}}`. Before, it was optional and recorded as `0`.
- The declared size and content type are checked against the
  attachment's `max_size` and `content_types` before the service is
  asked; a refusal is an `Ash.Error.Changes.InvalidArgument` on
  `:byte_size` or `:content_type`. Before, nothing was checked.
- A content type that is not given is recorded, and sent to the service,
  as `"application/octet-stream"`.
- No blob row is written until the service has returned a target. Before,
  the row was written first and removed again when the service refused.
- A declared checksum is accepted when the service's target says it will
  be verified in that algorithm, and refused with an
  `Ash.Error.Changes.InvalidArgument` on `:checksum` otherwise. The bundled services
  accept an MD5, which is compared at the attach with the MD5 the service
  reports; on Azure that is the blob's `Content-MD5` property of a block
  blob. On Azure a declared MD5 guards the transfer; the attach refuses a
  page or an append blob and a blob that a copy created, whose property
  their creator sets (run against Azurite; see "A direct upload that does
  not match is deleted"). It may not hold a client that means to store
  other bytes than it declared: on Azurite `Put Blob From URL` stored the
  MD5 of the bytes it copied and was refused at the attach, but it was
  not run against Azure.
  S3 by `PUT` also accepts a SHA-256 (see "S3 upload targets hold the
  client to what was declared"), which was refused before; the others
  refuse it.
- `:upload_expires_in` is new: the seconds the target accepts the upload,
  900 by default, at most the signed blob id's lifetime. A longer one is an
  `Ash.Error.Changes.InvalidArgument` on `:upload_expires_in`.

Who this affects: every caller of `prepare_direct_upload/3`, and the
client that asks it for a target.

What to do: pass the size of the file the client will send, and its
content type. The calls fail when they run, not when the code compiles,
so search for them.

```elixir
# before
AshStorage.Operations.prepare_direct_upload(MyApp.Post, :cover_image,
  filename: filename
)

# after
AshStorage.Operations.prepare_direct_upload(MyApp.Post, :cover_image,
  filename: filename,
  content_type: content_type,
  byte_size: byte_size
)
```

In a browser the size is `file.size`; in a LiveView external upload,
`entry.client_size`. See
[Direct uploads](direct-uploads.md#step-1-prepare-the-upload).

## S3 upload targets hold the client to what was declared

What changed in `AshStorage.Service.S3` (#117):

- A presigned `PUT` URL is signed for the target's `:headers`:
  `content-type` with the declared type, `content-length` with the
  declared size, and `content-md5` or `x-amz-checksum-sha256` for a
  declared checksum. Before, nothing but the host was signed, the target
  had no headers, and whatever type and size the client sent was stored.
  A request with another type or size, or bytes that do not match a
  declared checksum, is now refused by S3.
- A declared SHA-256 is accepted by a `PUT` target. Before, it was
  refused.
- A presigned `POST` form is built from the request: its policy holds
  the key, the declared type as `Content-Type`, and a
  `content-length-range` from the declared size to the declared size. It
  is dated when it is signed. Its fields are `key`, `Content-Type`,
  `policy`, `x-amz-algorithm`, `x-amz-credential`, `x-amz-date` and
  `x-amz-signature`. Before, its conditions came from the service's
  `:content_type` and `:max_size` options, it was dated at its expiry and
  it carried `x-amz-server-side-encryption: AES256`; RustFS refused that
  form. A declared SHA-256 is refused by a `POST` form.
- The service options `:content_type` and `:max_size` are no longer read;
  `AshStorage.Services.validate!/1` and the blob resource's verifier
  report them.

This was run against RustFS, an S3-compatible server, and not against
AWS.

Who this affects: clients that upload to an S3 target, and services
defined with `:content_type` or `:max_size`.

What to do: send the target's headers as they are given, and no other
`Content-Type`; allow them in the bucket's CORS
rules. Remove `:content_type` and `:max_size` from the service's
options; declare `max_size` and `content_types` on the attachment
instead.

```javascript
// before
const headers = new Headers(upload.headers || {});
headers.set("Content-Type", file.type);
await fetch(upload.url, { method: "PUT", body: file, headers });

// after
await fetch(upload.url, { method: "PUT", body: file, headers: upload.headers });
```

```elixir
# before
service :uploads,
        {AshStorage.Service.S3,
         bucket: "uploads",
         direct_upload_method: :post,
         content_type: "image/png",
         max_size: 10_000_000}

# after
service :uploads, {AshStorage.Service.S3, bucket: "uploads", direct_upload_method: :post}

has_one_attached :cover_image, max_size: {10, :megabyte}, content_types: ["image/png"]
```

See [Direct uploads](direct-uploads.md#what-an-s3-target-holds-the-client-to).

## An upload target is valid for 15 minutes

What changed: the target of a direct upload accepts the upload for 900
seconds, or for the `:upload_expires_in` option of
`AshStorage.Operations.prepare_direct_upload/3`, on every bundled
service. Before, an S3 `PUT` URL was valid for a day, an S3 `POST` form
for an hour, and an Azure SAS for the service's
`:direct_upload_expires_in` option, 900 seconds by default.
`:upload_expires_in` may not be longer than the signed blob id lives.
Azure's `:direct_upload_expires_in` is no longer read;
`AshStorage.Services.validate!/1` and the blob resource's verifier report
it.

Who this affects: clients that prepare an upload when the file is chosen
and send it later, or that retry an upload over a long time; Azure
services defined with `:direct_upload_expires_in`.

What to do: prepare the upload just before it is sent, or pass a longer
`:upload_expires_in`. Move a `:direct_upload_expires_in` of an Azure
service to that option.

```elixir
AshStorage.Operations.prepare_direct_upload(MyApp.Post, :cover_image,
  filename: filename,
  byte_size: byte_size,
  upload_expires_in: 3_600
)
```

## Azure upload targets name the declared type

What changed in `AshStorage.Service.AzureBlob` (#117): the headers of a
direct upload's target are `x-ms-blob-type: BlockBlob`,
`x-ms-blob-content-type` with the declared content type, and
`content-md5` with a declared MD5. A client that sends them as given
gets the blob stored with the declared type, and a body that does not
match the `content-md5` is refused. The SAS binds neither the size nor
the type: a client that sends another `x-ms-blob-content-type`, or
another number of bytes, gets that stored, and the attach refuses it
(see "A direct upload that does not match is deleted"). Before, the target had a `content-type` header taken from
the service's `:content_type` option. The service's `:content_type`
option now applies to `upload/3` only. A declared SHA-256 is refused, as
it was before.

The SAS is now signed with create permission only (`sp=c`, before
`sp=cw`): it takes one `Put Blob` of a blob that does not exist yet. A
client that uploaded in blocks (`Put Block` and `Put Block List`)
through the target, uploaded a second time to it, or set the blob's
properties with it, is refused. Uploads in blocks and multipart uploads
are not part of direct uploads.

This was run against Azurite, the Azure Storage emulator, and not
against Azure.

Who this affects: clients that upload to an Azure target, in particular
ones that upload in blocks, and Azure services that set `:content_type`
for their direct uploads.

What to do: send the target's headers as they are given, in one `PUT`
of the whole file, and allow `x-ms-blob-content-type` and `content-md5`
in the storage account's CORS rules. Pass the content type to
`prepare_direct_upload/3` instead of the service's option.

```elixir
# before
service :uploads,
        {AshStorage.Service.AzureBlob,
         account: "myaccount", container: "uploads", content_type: "image/png"}

# after
service :uploads, {AshStorage.Service.AzureBlob, account: "myaccount", container: "uploads"}

AshStorage.Operations.prepare_direct_upload(MyApp.Post, :cover_image,
  filename: filename,
  content_type: "image/png",
  byte_size: byte_size
)
```

## Azure takes no direct uploads with a configured SAS token

What changed: `AshStorage.Service.AzureBlob` does not grant
`:direct_upload` when a SAS token is configured, by `:sas_token` or by
the environment variable `:sas_token_env` names
(`AZURE_STORAGE_SAS_TOKEN` by default), and
`AshStorage.Operations.prepare_direct_upload/3` returns
`{:error, %AshStorage.Error.Unsupported{capability: :direct_upload}}`
before any blob is created. Before, the target it returned was the
blob's URL with the configured token appended: the client received the
token itself, for the whole container, with every permission it has,
for as long as it lives.

Who this affects: applications that do direct uploads to Azure with a
configured SAS token.

What to do: configure an account key, from which the service signs a SAS
for one blob and for the upload's lifetime, and remove the SAS token
from the service that takes direct uploads. A service with an account
key and no token takes them.

```elixir
# before
service :uploads,
        {AshStorage.Service.AzureBlob,
         account: "myaccount", container: "uploads", sas_token_env: "AZURE_UPLOADS_SAS"}

# after
service :uploads,
        {AshStorage.Service.AzureBlob,
         account: "myaccount", container: "uploads", account_key_env: "AZURE_STORAGE_ACCOUNT_KEY"}
```

See [Direct uploads](direct-uploads.md#setup).

## A direct upload that does not match is deleted

What changed (#79): the first attach of a direct upload by its signed id
compares what the service reports with `head/2` with what was declared
to `AshStorage.Operations.prepare_direct_upload/3`:

- the size must be the declared one, and within the `max_size` of the
  attachment it is attached to;
- the content type must be the declared one, where the service reports
  one (S3 and Azure do), and within that attachment's `content_types`;
- the checksum must be the declared one, as before, and a service that
  reports none in the declared algorithm is now a mismatch;
- on Azure, the blob must be a block blob that no copy created: a page
  or an append blob, and a copy, created with the target's SAS are
  refused (run against Azurite).

A size or a content type that is not the declared one, and an Azure blob
that is not a block blob or that a copy created, is an `Ash.Error.Changes.InvalidArgument` on
the signed id's argument, `"does not match the upload that was
prepared"`, with `vars` `reason`, `expected` and `actual`. A size over the
limit is the error of the rule (see "Attached files have a size limit").
A checksum that does not match is `AshStorage.Error.ChecksumMismatch`, as
before; where the service reported no checksum in the declared algorithm
the attach failed with `Ash.Error.Unknown` around an atom,
and now fails with `ChecksumMismatch`, `actual: nil`.

In each case the upload is deleted from the service before the error is
returned, and its blob's row stays pending: while the target is valid,
the client can send the right file to it and attach the same signed id.
The sweep removes the row and whatever lies under its key once the blob
resource's grace period has passed, as it removed a pending row before.
A declared size over the limit of the attachment the blob comes to is
refused before the service is asked, and the blob and its upload are
kept, as for a refused content type. The row of a confirmed blob becomes
stored with the size the service reports.

| | Before | After |
| --- | --- | --- |
| compared at the attach | the checksum | the size, the limit, the content type, the checksum, and on Azure the blob's type |
| after a mismatch | the row stayed pending, and the object stayed until the sweep; the same signed id could be tried again | the object is deleted and the row stays pending until the sweep; the same signed id attaches the right file, sent to the same target while it is valid |
| the row's `byte_size` | what the client declared, `0` when it declared none | what the service reports |

An upload that has not arrived fails with `AshStorage.Error.NotFound` and
keeps its row, as before. A blob that is stored already, attached to a
second record, is never deleted here. A direct upload prepared before the
upgrade, whose size was not recorded, attaches as before, held to the
attachment's limit by the size the service reports.

Who this affects: clients of direct uploads, which have to send the file
they declared, and code that handles the failure of the attach.

What to do: after a mismatch, send the right file to the same target
again before the same signed id, or prepare the upload again once the
target has expired. A mismatch of the size or the content type is now an
`InvalidArgument` with a `reason` in its `vars`.

```elixir
# before: after a checksum mismatch the same signed id could be sent again
case Ash.update(changeset) do
  {:error, %Ash.Error.Invalid{errors: [%AshStorage.Error.ChecksumMismatch{}]}} -> :send_again
  result -> result
end

# after: the same, and for a size or a content type that is not the declared one
case Ash.update(changeset) do
  {:error, %Ash.Error.Invalid{errors: [%AshStorage.Error.ChecksumMismatch{}]}} ->
    :send_again

  {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.InvalidArgument{vars: vars}]}} = result ->
    if vars[:reason], do: :send_again, else: result

  result ->
    result
end
```

See [What the attach compares](direct-uploads.md#what-the-attach-compares).

## S3 and Azure need Req 0.7

What changed (#90): the S3 and Azure services need Req 0.7 or later,
where Req 0.5 was allowed. `AshStorage.Service.S3` and
`AshStorage.Service.AzureBlob` read a file as the stream is consumed, on
a pool of connections apart from their other requests, sized by the new
options `:read_pool_size` (50 by default) and `:read_pool_timeout` (5000
milliseconds by default). Before, an S3 read went through the pool of the
other S3 requests, with Finch's 50 connections for all of them, and an
Azure read through Req's default pool, which it shared with every other
use of Req to that host. An application can now have up to
`:read_pool_size` connections to the endpoint for reads besides those of
its other requests. A read that finds the read pool full waits
`:read_pool_timeout` and is `AshStorage.Error.Unavailable` with the
reason `:pool_timeout`, where Finch's `RuntimeError` was raised.
`AshStorage.Services.validate!/1` and the blob resource's verifier
report a value of either option that is not a positive integer.

Who this affects: applications that have Req 0.5 or 0.6 among their
dependencies, whether or not they use S3 or Azure, since their
dependencies no longer resolve; applications that hold many S3 or Azure
reads open at once.

What to do: update Req to 0.7 or later. Set `:read_pool_size` where more
than 50 reads of an endpoint are open at once.

```elixir
# mix.exs
{:req, "~> 0.7"}
```

## A variant's URL no longer generates it

What changed (#74):

- Loading `<name>_<variant>_url` or `<name>_<variant>_urls` never
  generates the variant and writes nothing. Before, it generated a variant
  that had no row, whatever its `generate` mode, and returned `nil` when
  that failed.
- Where the attachment's URLs go through the application, with
  `serve_through :app` or on a service that makes no URLs and a blob
  resource with a `base_url`, a variant's URL leads to the variant at
  `AshStorage.Plug.Blobs`, whatever its mode, and is made without reading
  the variant's row. It is `nil` when no file is attached or the variant
  does not accept the file. The first request to it generates the variant
  if no call has; see
  [Variants through the application](serving.md#variants-through-the-application).
- Where they point at the service, a variant's URL is the service's URL of
  the variant once it is ready, and `nil` until then. A `generate: :oban`
  variant's URL is `nil` until its job has run.
- So nothing would generate a variant with `generate: :on_demand` on an
  attachment whose URLs point at the service. Such a variant does not
  compile unless its attachment declares `serve_through :app`, itself or
  through the `storage` section. The error names the variant and the
  attachment. A service that makes no URLs does not count: which service an attachment uses, and what it grants,
  can come from the configuration, so it is known at run time only.
- `AshStorage.Operations.ensure_variant/4` generates the variants of a
  record's files when you call it.

Who this affects: every application with a variant that declares
`generate: :on_demand`; applications whose variant URLs, through the
service, relied on the read to generate a variant that was missing, such as the variants of files attached before the variant
was declared, or of an `:oban` variant whose job has not run or failed.

What to do:

1. The compile error names one variant at a time. For each, either serve
   its attachment through the application, mount `AshStorage.Plug.Blobs`
   and give the blob resource a `base_url` and a `signing_secret` (see
   [Serving blobs through the application](serving.md#serving-blobs-through-the-application)):

   ```elixir
   storage do
     serve_through :app

     has_one_attached :avatar do
       variant :thumb, {MyApp.Thumbnail, width: 200}, generate: :on_demand
     end
   end
   ```

   This moves every URL of the attachment to the application, `avatar_url`
   as well as the variant's. Or generate it when the file is attached, with `generate: :eager`, or
   `generate: :oban` and the `:generate_variant` trigger (see
   [Variants](variants.md#oban-setup)):

   ```elixir
   has_one_attached :avatar do
     variant :thumb, {MyApp.Thumbnail, width: 200}, generate: :eager
   end
   ```

2. Through the service, the variants of files you already have stay
   missing until something generates them. Generate them once with
   `ensure_variant/4`, for example over your records:

   ```elixir
   for post <- Ash.read!(MyApp.Post) do
     {:ok, _} = AshStorage.Operations.ensure_variant(post, :avatar, :thumb)
   end
   ```

   The loop stops at the first file whose variant fails. Under read
   policies, both calls see only what a caller without an actor sees; pass
   the options your policies need.

3. Treat a `nil` variant URL as "not ready yet", for example with a
   placeholder.

## What a transform returns is checked

What changed:

- The `:content_type` a variant's transform returns must be a media type,
  `type/subtype`, and is stored as it is compared: trimmed, lower-cased
  and without parameters. Before, any value was stored.
- The `:filename` it returns must be a non-empty string without `/`, `\`
  or control characters. Before, any value was stored, and one the row
  could not take failed the last write of the variant's row.
- A value that breaks either rule fails the generation, as an
  `{:error, reason}` from the transform does: the variant's row is
  `:failed` with the reason. A `nil` counts as not returned, and the
  default applies: the source's content type, and
  `<variant>_<filename>`.
- `transform/4` replaces `transform/3`. Its fourth argument is a map of the
  source blob's filename, content type, size, metadata and analysis.

Who this affects: variant modules that return a content type that is not
a media type, such as `"jpeg"` or `"image/*"`, or a filename with a path
in it.

What to do: return a media type such as `"image/jpeg"`, and a filename
without a directory, for example with `Path.basename/1`. Variants that
failed this way are `:failed`: `AshStorage.Operations.ensure_variant/4`
tries them again, and so does an upload of the file or an attach of the
blob to another record; attaching a blob that the record already holds
through that attachment starts nothing.

## Custom services

The service behaviour, `AshStorage.Service`, changes on the way to 1.0. This
section lists each change a custom service has to make, and what
changes for code that calls a service.

### Errors are structs

What changed: a service returns `{:error, error}` where `error` is one of the
exceptions in `AshStorage.Error`, instead of an atom or a provider's term.
The bundled services do so, and the library uses the same exceptions where
it checks something itself.

| Condition | Before | After |
|---|---|---|
| no file under the key | `:not_found` | `%AshStorage.Error.NotFound{}` |
| a Disk key that names a directory, or a path below a file | `:eisdir`, `:enotdir` | `%AshStorage.Error.NotFound{}` |
| credentials or signature refused | `{401, body}`, `{403, body}`, `:eacces` | `%AshStorage.Error.Denied{}` |
| the service failed or could not be reached | `{500, body}`, a transport error, `:enospc` | `%AshStorage.Error.Unavailable{}` |
| the request cannot succeed | `:missing_credentials`, `:einval`, `{400, body}` | `%AshStorage.Error.Invalid{}` |
| the bytes do not match their checksum | `:checksum_mismatch`, `{400, body}` | `%AshStorage.Error.ChecksumMismatch{}` |

`AshStorage.Error.Unsupported` is for a service that cannot do what was
asked. Each exception has `:service`, `:operation` and `:key`, and some a
`:reason`, which is a status, an error code of the provider or a POSIX
error. None holds a response body or an option value. Each is reported
inside the Ash error of its class when it leaves an action, so
`Exception.message/1` of the action's error names it.

Who this affects: code that matches the error of
`AshStorage.Operations.download/2`, `stream_download/2` or a service
callback, and custom services.

What to do: match the struct instead of the atom.

```elixir
# before
case AshStorage.Operations.download(blob) do
  {:error, :not_found} -> :gone
  {:error, :checksum_mismatch} -> :corrupt
  other -> other
end

# after
case AshStorage.Operations.download(blob) do
  {:error, %AshStorage.Error.NotFound{}} -> :gone
  {:error, %AshStorage.Error.ChecksumMismatch{}} -> :corrupt
  other -> other
end
```

In a custom service, return the exception that fits, with the service's
name from the context, the callback's name and the key:

```elixir
# before
def download(key, ctx) do
  case fetch(key, ctx) do
    {:ok, data} -> {:ok, data}
    {:error, :missing} -> {:error, :not_found}
    {:error, reason} -> {:error, reason}
  end
end

# after (with the read as `stream/3`, see "A service reads through stream/3")
def stream(key, ctx, _opts) do
  case fetch(key, ctx) do
    {:ok, data} ->
      {:ok, [data]}

    {:error, :missing} ->
      {:error, %AshStorage.Error.NotFound{service: ctx.service, operation: :stream, key: key}}

    {:error, reason} ->
      {:error,
       %AshStorage.Error.Unavailable{
         service: ctx.service,
         operation: :stream,
         key: key,
         reason: reason
       }}
  end
end
```

`delete/2` returns `:ok` for a key with no file, not `NotFound`.

### A service states what it grants

What changed: a service implements `capabilities/1`, which lists what may
be done with it as its context configures it, and `head/2`, which is no
longer optional. It should `use AshStorage.Service` rather than set
`@behaviour AshStorage.Service`; see "A service uses
`AshStorage.Service`". The callbacks
`exists?/2`, `upload_many/2` and `delete_many/2` are removed: the library
never called the last two, and `head/2` answers what `exists?/2` did.

One capability is `:direct_upload`: a service that grants it
takes `AshStorage.Operations.prepare_direct_upload/3`, which calls its
`direct_upload/3` (see "A direct upload takes a request and returns a
target"). Without it that call returns
`{:error, %AshStorage.Error.Unsupported{capability: :direct_upload}}`
before any blob is created. `AshStorage.Service.S3`,
`AshStorage.Service.AzureBlob` and `AshStorage.Service.Test` grant it,
AzureBlob not with a configured SAS token (see "Azure takes no direct
uploads with a configured SAS token").
Their `direct_upload/2` is removed from `AshStorage.Service.Disk` and
`AshStorage.Service.Mirror`. Disk's returned a URL that nothing received;
Disk now grants `:direct_upload` with an `:upload_url` and an `:upload_secret`,
and `AshStorage.Plug.DiskUpload` receives the upload (#81). A Mirror's
went to its primary alone, and a Mirror takes none (#78). A name
outside the known capabilities raises `ArgumentError` naming the module,
and `AshStorage.Services.validate!/1` reports it, as it reports a module
without `capabilities/1` or `head/2`, one whose `capabilities/1` does not
return a list, and one that grants `:direct_upload` without
`direct_upload/3`. The other capabilities are listed under "Capabilities"
in `AshStorage.Service`; `:logical_checksum` is described in "New blobs
carry a SHA-256 checksum".

A direct upload is confirmed with `head/2` before it is attached. A service
without `head/2` used to skip that check; every service has it now.

Who this affects: custom services; code that calls `exists?/2`,
`upload_many/2` or `delete_many/2`; applications that prepare direct uploads
for an attachment on Disk or on a Mirror.

What to do: in a custom service, `use AshStorage.Service`, add
`capabilities/1` and `head/2`, and remove the three callbacks.

```elixir
# before
defmodule MyApp.Storage.CustomService do
  @behaviour AshStorage.Service

  @impl true
  def exists?(key, ctx), do: {:ok, MyApp.Store.member?(key, ctx)}

  @impl true
  def direct_upload(key, ctx), do: {:ok, %{url: MyApp.Store.signed_put(key, ctx)}}

  # upload/3, download/2, delete/2, url/2 ...
end
```

```elixir
# after
defmodule MyApp.Storage.CustomService do
  use AshStorage.Service

  @impl true
  def capabilities(_ctx), do: [:direct_upload, :logical_checksum]

  @impl true
  def head(key, ctx) do
    case MyApp.Store.stat(key, ctx) do
      {:ok, size} -> {:ok, %{byte_size: size, checksum: nil, content_type: nil}}
      :missing -> {:error, %AshStorage.Error.NotFound{operation: :head, key: key}}
    end
  end

  @impl true
  def direct_upload(key, ctx, %AshStorage.DirectUpload.Request{}) do
    {:ok, %AshStorage.DirectUpload.Target{url: MyApp.Store.signed_put(key, ctx), method: :put}}
  end

  # upload/3, stream/3, delete/2, url/3 ...
end
```

Replace a call of `exists?/2` with `head/2`:

```elixir
# before
{:ok, true} = MyApp.Storage.CustomService.exists?(key, ctx)

# after
{:ok, _info} = MyApp.Storage.CustomService.head(key, ctx)
```

For an attachment on Disk that took direct uploads, give the service an
`:upload_url` and an `:upload_secret` and mount `AshStorage.Plug.DiskUpload` at
the `:upload_url` (see [Disk](direct-uploads.md#disk)). For an attachment on a Mirror, name a service that grants `:direct_upload` on that
attachment, or upload through the server with
`AshStorage.Operations.attach/4`.

### `upload/3` receives a source and returns a state

What changed: `upload/3` receives an `AshStorage.Service.Source` instead of
the data, and returns `{:ok, %{}}` or `{:ok, %{state: map}}` instead of
`:ok` or `{:ok, extra_blob_attrs}`. The source carries the bytes, which a
service reads with `AshStorage.Service.Source.stream/1` or
`AshStorage.Service.Source.binary/1`, their size, their SHA-256, the
filename and content type, and a local path when there is one. A result
with a key other than `:state`, or of another shape, a bare `:ok`
included, fails the upload with `{:error, %ArgumentError{}}` naming the
service and the keys, and the file and the blob's row are removed as after
any failed upload: a service can no longer
set the blob's attributes (#176), so it can no longer overwrite the
`metadata` the caller gave, nor set the `checksum`.

Who this affects: custom services, and code that calls a service's
`upload/3` itself.

What to do: take the source, read the bytes from it, and return a map.

```elixir
# before
@impl true
def upload(key, data, ctx) do
  with :ok <- MyApp.Store.put(key, IO.iodata_to_binary(data), ctx) do
    {:ok, %{metadata: %{"etag" => MyApp.Store.etag(key, ctx)}}}
  end
end
```

```elixir
# after
@impl true
def upload(key, %AshStorage.Service.Source{} = source, ctx) do
  # the store refuses bytes that do not match the checksum
  {:sha256, sha256} = source.checksum
  data = AshStorage.Service.Source.binary(source)

  with :ok <- MyApp.Store.put(key, data, ctx, sha256: sha256) do
    {:ok, %{state: %{"etag" => MyApp.Store.etag(key, ctx)}}}
  end
end
```

A call of a service's `upload/3` builds the source:

```elixir
# before
:ok = AshStorage.Service.Disk.upload(key, "hello", ctx)

# after
{:ok, %{}} =
  AshStorage.Service.Disk.upload(key, AshStorage.Service.Source.new("hello"), ctx)
```

### What a service keeps per blob

What changed: what a service needs to remember about a file goes into its
state: a map with string keys and JSON values, returned as `:state` from
`upload/3`. The library writes it on the blob's row when the blob is
stored, and for a variant when its generation ends, under
`ash_storage["service"]`, and does not look inside. Every later call for
that blob gets it back as `ctx.state`: `stream/3` (`download/2` and
`stream_download/2` before it), `head/2`, `delete/2` and `url/3`. A blob
whose service returned no state has none. `AshStorage.Service.Mirror`
keeps its children's states under their names,
`%{"primary" => state, "backup" => state}`, and hands each
child the entry under its name, whatever its role is now, so swapping the
primary and a mirror keeps every child's state. Renaming a child means
moving its entry in the rows' state, as renaming any service means moving
its rows. `inspect/1` shows neither the state nor the service's options:
a context leaves out `state` and `service_opts`, and a blob its
`ash_storage` attribute.

Who this affects: custom services that returned attributes to keep on
the blob, such as an encryption layer's key id.

What to do: return it as `:state` and read it from `ctx.state`.

```elixir
# before: kept in the blob's metadata, read back from the blob
def upload(key, data, ctx) do
  :ok = MyApp.Store.put(key, data, ctx)
  {:ok, %{metadata: %{"key_id" => ctx.service_opts[:key_id]}}}
end

def download(key, ctx), do: MyApp.Store.get(key, ctx.blob.metadata["key_id"], ctx)
```

```elixir
# after
def upload(key, source, ctx) do
  :ok = MyApp.Store.put(key, AshStorage.Service.Source.binary(source), ctx)
  {:ok, %{state: %{"key_id" => ctx.service_opts[:key_id]}}}
end

def stream(key, ctx, _opts) do
  with {:ok, data} <- MyApp.Store.get(key, ctx.state["key_id"], ctx), do: {:ok, [data]}
end
```

Rows stored before the upgrade have no state: what the service returned
then is still in the attributes it set, such as `metadata`, and `ctx.state`
is `nil` for them. Read both places until those rows are gone, or move the
values into the state. On Postgres, for a service declared as `:encrypted`
whose rows hold `"key_id"` in `metadata`:

```sql
UPDATE storage_blobs
SET ash_storage = jsonb_set(coalesce(ash_storage, '{"v": 1}'::jsonb), '{service}',
      jsonb_build_object('key_id', metadata -> 'key_id')),
    metadata = metadata - 'key_id'
WHERE service_name = 'encrypted' AND metadata ? 'key_id';
```

It leaves the rows of other services, and rows without the value, as they
are, and keeps the rest of `ash_storage`. Run it after the rows name their
service, see "A blob's row names its service".

### A service verifies an upload in transit

What changed: the context no longer carries `:expected_md5`, and the
functions `put_expected_md5/2` and `put_blob_metadata/2` of
`AshStorage.Service.Context` are removed. A service takes the checksum to
verify from the source it is given: the SHA-256 is in `source.checksum`, and
`AshStorage.Service.Source.checksum(source, :md5)` computes the MD5. The
filename and content type of an upload are in the source as well, and
those of a URL in its options; the context carries neither (see "The
context carries no filename or content type"). A service's
`download/2` no longer verifies: `AshStorage.Operations.download/2` checks
the bytes against the blob's checksum after the read, in either algorithm.

`head/2` returns `%{byte_size:, checksum:, content_type:}`, with the
checksum as `{:md5, base64}` or `{:sha256, base64}`, or `nil`, in place of
`%{etag:, content_md5:, byte_size:}`. A direct upload is confirmed against
it in the algorithm it names: a declared MD5 must meet a reported MD5.

The bundled services: S3 sends `x-amz-checksum-sha256` on its `PUT` and
reports the object's SHA-256 when it holds one for the whole object, else
the MD5 of a single-`PUT` ETag. Azure sends `Content-MD5` and reports it.
Disk compares the SHA-256 of what it wrote before it replaces the file,
and reports the SHA-256. `AshStorage.Service.Test` compares the SHA-256
and reports the MD5. Each refuses an upload that does not match with
`AshStorage.Error.ChecksumMismatch` and stores nothing.

Who this affects: custom services, and code that builds a context with
`put_expected_md5/2` or `put_blob_metadata/2` or reads what `head/2`
returns.

What to do: verify the upload from the source, and return the new shape
from `head/2`.

```elixir
# before
def upload(key, data, ctx) do
  MyApp.Store.put(key, data, content_md5: ctx.expected_md5, type: ctx.content_type)
end

def head(key, ctx) do
  with {:ok, stat} <- MyApp.Store.stat(key, ctx) do
    {:ok, %{etag: stat.etag, content_md5: stat.md5, byte_size: stat.size}}
  end
end
```

```elixir
# after
def upload(key, source, ctx) do
  {:md5, md5} = AshStorage.Service.Source.checksum(source, :md5)
  data = AshStorage.Service.Source.binary(source)

  with :ok <- MyApp.Store.put(key, data, content_md5: md5, type: source.content_type) do
    {:ok, %{}}
  end
end

def head(key, ctx) do
  with {:ok, stat} <- MyApp.Store.stat(key, ctx) do
    {:ok, %{byte_size: stat.size, checksum: {:md5, stat.md5}, content_type: stat.type}}
  end
end
```

A call of `url/2` (`url/3` now) passes the blob's filename and content type
in the URL options (see "A service gives URLs through `url/3`"):

```elixir
# before
ctx = AshStorage.Service.Context.put_blob_metadata(ctx, filename: blob.filename)
url = MyApp.Storage.CustomService.url(key, ctx)

# after
options = %AshStorage.Service.UrlOptions{filename: blob.filename}
{:ok, url} = MyApp.Storage.CustomService.url(key, ctx, options)
```

### A service reads through `stream/3`

What changed: a service implements `stream/3` instead of `download/2` and
the optional `stream_download/2`. It returns `{:ok, enumerable}` of
binaries, read as the enumerable is consumed; an error known before the
first byte is returned, a key that holds nothing being
`AshStorage.Error.NotFound` and never an empty enumerable, and an error in
the middle of the read is raised as one of the exceptions of
`AshStorage.Error`. Its third argument holds options: `:range`, `{first,
last}` in bytes, is passed only to a service that grants the new `:range`
capability. Disk, S3, Azure and the test service grant it, and a Mirror
when every child does.
`AshStorage.Operations.stream_download/2` takes `range:`, and returns
`AshStorage.Error.Unsupported` for a service that does not grant it.

The library reads a whole file through the stream: `AshStorage.Operations.download/2`
collects it and verifies the bytes, and returns an error raised in the
middle of the read as `{:error, error}`. `AshStorage.Plug.Blobs` sends the
stream as it reads it. A service error from a read names the operation `:stream`,
where it named `:download` or `:stream_download`.

The `:decode_body` option of S3 and Azure is removed: a read always gets
the stored bytes, where the option made the one element of the stream a
decoded term that no read of the library could use. `AshStorage.Services.validate!/1`,
and the blob resource when it compiles, report a definition that still
gives it.

Who this affects: custom services, code that calls a service's
`download/2` or `stream_download/2`, or matches `operation: :download` on a
service's error, and S3 or Azure definitions with `:decode_body`.

What to do: implement `stream/3`; grant `:range` when it honours the
option.

```elixir
# before
@impl true
def download(key, ctx), do: MyApp.Store.get(key, ctx)

@impl true
def stream_download(key, ctx), do: MyApp.Store.stream(key, ctx)
```

```elixir
# after
@impl true
def stream(key, ctx, opts) do
  case Keyword.get(opts, :range) do
    nil -> MyApp.Store.stream(key, ctx)
    {first, last} -> MyApp.Store.stream_range(key, first, last, ctx)
  end
end

@impl true
def capabilities(_ctx), do: [:logical_checksum, :range]
```

To read a file, go through a blob, or collect the service's stream:

```elixir
# before
{:ok, data} = MyApp.Storage.CustomService.download(key, ctx)

# after
{:ok, data} = AshStorage.Operations.download(blob)
{:ok, chunks} = MyApp.Storage.CustomService.stream(key, ctx, [])
data = IO.iodata_to_binary(Enum.to_list(chunks))
```

Remove `:decode_body` from S3 and Azure definitions, and decode what you
read where you need a term:

```elixir
# before
services: [s3: {AshStorage.Service.S3, bucket: "uploads", decode_body: true}]

# after
services: [s3: {AshStorage.Service.S3, bucket: "uploads"}]
{:ok, json} = AshStorage.Operations.download(blob)
data = Jason.decode!(json)
```

### Two `Operations` functions are removed

What changed: the functions `delete_from_service/3` and
`stream_download_from_service/3` of `AshStorage.Operations`, which took a
service module, a context and a key, are removed.

Who this affects: code that calls them.

What to do: go through the blob, whose row names its service:
`AshStorage.Operations.download/2` and `stream_download/2` to read it, and
`AshStorage.Operations.purge/3` on the record it is attached to, to remove
the file with its rows.

```elixir
# before
:ok = AshStorage.Operations.delete_from_service(service_mod, ctx, blob.key)
{:ok, chunks} = AshStorage.Operations.stream_download_from_service(service_mod, ctx, blob.key)

# after
{:ok, chunks} = AshStorage.Operations.stream_download(blob)
AshStorage.Operations.purge(post, :documents, blob_id: blob.id)
```

### A service gives URLs through `url/3`

What changed: a service implements `url/3` in place of `url/2`. It receives
an `AshStorage.Service.UrlOptions` and returns `{:ok, url}` or an error,
where `url/2` returned a string and raised when it could not sign one (S3
and Azure with `presigned: true` and no credentials). It is called only
when the service grants the new `:url` capability; the URL calculations
then fail with `%AshStorage.Error.Unsupported{capability: :url}`, as they
fail with any error `url/3` returns.

The options carry `disposition` (`:attachment`, `:inline` or `nil`),
`filename` and `content_type`. A service that grants `:url_disposition`
makes the response to its URL carry them: `Content-Disposition` with the
filename, and for `:inline` the content type. With `disposition: nil` the
service does what it does by default, and the filename and content type
are hints, which Disk puts in its URL. A value in the options wins over a
service option of the same name, and `nil` leaves that option in place.
The URL calculations pass `disposition: nil` with the blob's filename and
content type, so the URLs they return are the ones of before, except that
the blob's filename now wins over a `:filename` set on a Disk service.

| Service | `:url` | `:url_disposition` |
|---|---|---|
| `AshStorage.Service.Disk` | with a `:base_url` | with a `:url_secret` too |
| `AshStorage.Service.S3` | always | with `presigned: true` |
| `AshStorage.Service.AzureBlob` | always | with `presigned: true`, unless it uses a configured SAS token |
| `AshStorage.Service.Mirror` | as its primary | as its primary |
| `AshStorage.Service.Test` | always | always |

S3 with `presigned: true` now signs `response-content-disposition` and
`response-content-type` into the URL when a disposition is given. A Disk
service without a `:base_url` returns
`%AshStorage.Error.Invalid{reason: :missing_base_url}` where it raised.

Who this affects: custom services; code that calls a service's `url/2`;
Disk services with a `:filename` option.

What to do: implement `url/3`, grant `:url`, and grant `:url_disposition`
if the URL can carry the options:

```elixir
# before
@impl true
def url(key, ctx), do: MyApp.Store.public_url(key, ctx)
```

```elixir
# after
@impl true
def capabilities(_ctx), do: [:logical_checksum, :url]

@impl true
def url(key, ctx, %AshStorage.Service.UrlOptions{}), do: {:ok, MyApp.Store.public_url(key, ctx)}
```

Match the result where a service's URL is asked for directly:

```elixir
# before
url = AshStorage.Service.S3.url(blob.key, ctx)

# after
{:ok, url} = AshStorage.Service.S3.url(blob.key, ctx, %AshStorage.Service.UrlOptions{})
```

### A service uses `AshStorage.Service`

What changed: 1.x supports services that `use AshStorage.Service`, not
ones that only set `@behaviour AshStorage.Service` (#105). Both compile
and run the same today, and nothing checks which a service does. A later
1.x version may add an optional callback whose default only `use` gives,
and a service that sets only the behaviour would then miss it.

Who this affects: custom services that set `@behaviour AshStorage.Service`.

What to do: replace the attribute with `use`.

```elixir
# before
defmodule MyApp.Storage.CustomService do
  @behaviour AshStorage.Service

  # callbacks ...
end
```

```elixir
# after
defmodule MyApp.Storage.CustomService do
  use AshStorage.Service

  # callbacks ...
end
```

### The context carries no filename or content type

What changed: `AshStorage.Service.Context` no longer has the fields
`:filename` and `:content_type` (#105), and `Context.new/2` ignores them
in its extras. The library set them only when it asked a service for a
URL: in the URL calculations, `AshStorage.Operations.blob_url/2` and a
redirect of `AshStorage.Plug.Blobs`. `url/3` gets the same values in its
`AshStorage.Service.UrlOptions`. In every other callback they were `nil`;
an upload has the filename and content type in its
`AshStorage.Service.Source`.

A service that still reads `ctx.filename` or `ctx.content_type` compiles,
and fails when it is called: `AshStorage.Operations.blob_url/2` raises
`KeyError`, and a read that loads a `<name>_url` calculation raises an
error that holds the `KeyError`.

Who this affects: custom services that read `ctx.filename` or
`ctx.content_type`, and code that builds a context with them.

What to do: read them from the URL options in `url/3`.

```elixir
# before
@impl true
def url(key, ctx, _options) do
  {:ok, MyApp.Store.public_url(key, ctx, filename: ctx.filename, type: ctx.content_type)}
end
```

```elixir
# after
@impl true
def url(key, ctx, %AshStorage.Service.UrlOptions{} = options) do
  {:ok,
   MyApp.Store.public_url(key, ctx, filename: options.filename, type: options.content_type)}
end
```

A `Context.new/2` that passes `filename:` or `content_type:` builds a
context without them; pass them in `UrlOptions` to `url/3` instead.

### A direct upload takes a request and returns a target

What changed: a service implements `direct_upload/3` instead of
`direct_upload/2`. It receives an `AshStorage.DirectUpload.Request` with
what the client declared to `AshStorage.Operations.prepare_direct_upload/3`
(see "A direct upload's request is complete") and returns
`{:ok, %AshStorage.DirectUpload.Target{}}` instead of a map. The target's
`:headers` and `:fields` are maps of strings, and its
`:checksum_algorithm` names the algorithm of the declared checksum when
the upload will be verified against it, `nil` when it will not be. Any
other result fails `prepare_direct_upload/3` with
`{:error, %ArgumentError{}}`, and no blob row is written. S3 and Azure now
report `:expires_at` (see "An upload target is valid for 15 minutes").

Who this affects: custom services that grant `:direct_upload`, and code
that calls `direct_upload/2` of a bundled service.

What to do: add the request argument and return a target.

```elixir
# before
@impl true
def direct_upload(key, ctx) do
  {:ok, %{url: signed_url(key, ctx), method: :put, headers: [{"x-upload", "1"}]}}
end

# after
@impl true
def direct_upload(key, ctx, %AshStorage.DirectUpload.Request{} = request) do
  {:ok,
   %AshStorage.DirectUpload.Target{
     url: signed_url(key, ctx),
     method: :put,
     headers: %{"x-upload" => "1"},
     expires_at: DateTime.add(DateTime.utc_now(), 900),
     checksum_algorithm: if(match?({:md5, _}, request.checksum), do: :md5)
   }}
end
```

Set `:checksum_algorithm` when the service can confirm the declared
checksum in that algorithm, as S3 and Azure do for an MD5: the attach
confirms the upload with `head/2`.
See [Direct uploads](direct-uploads.md#step-1-prepare-the-upload).

### A direct upload's request is complete

What changed: the `AshStorage.DirectUpload.Request` a service's
`direct_upload/3` receives has every field set. Before, `:expires_in` and
`:max_size` were `nil`, and `:content_type` and `:byte_size` were `nil`
when the client declared none. Now `:byte_size` is the declared size,
which the client must give; `:content_type` is the declared type, or
`"application/octet-stream"`; `:expires_in` is how long the target should
accept the upload, 900 seconds unless the caller passes
`:upload_expires_in`; and `:max_size` is the attachment's size limit in
bytes, `nil` for `:infinity`. Only `:checksum` is `nil`, when none was
declared. The declared size and type are within the attachment's rules
when the service is asked.

A declared checksum is now refused by `prepare_direct_upload/3` with an
`Ash.Error.Changes.InvalidArgument` on `:checksum` unless the target's
`:checksum_algorithm` names its algorithm. Before, a SHA-256 was refused
by the library and an MD5 was accepted whatever the target said.

Who this affects: custom services that grant `:direct_upload`.

What to do: build the target from the request, and return
`:checksum_algorithm` only for a checksum the upload will be verified
against, by the service as it receives the bytes or by `head/2` when the
upload is attached.

```elixir
# before
checksum_algorithm: :md5

# after
checksum_algorithm: if(match?({:md5, _}, request.checksum), do: :md5)
```

### The attach compares what `head/2` reports

What changed: when a direct upload is attached, the `:byte_size` that
`head/2` reports must be the declared size, and its `:content_type`, when
it is not `nil`, the declared type (see "A direct upload that does not
match is deleted"). Before, only `:checksum` was compared. A `head/2` may
also report `:mismatch`, `{reason, expected, actual}`, for an object that
is not of the kind the service's targets store; the attach refuses it
with that reason.

Who this affects: custom services that grant `:direct_upload`.

What to do: report the size of the bytes `stream/3` yields for the key,
not `nil`: a direct upload whose size the service cannot tell is refused.
A service that transforms what it stores, so that the stored size is not
the size the client sent, cannot take direct uploads.

```elixir
# before
{:ok, %{byte_size: nil, checksum: nil, content_type: nil}}

# after
{:ok, %{byte_size: byte_size(data), checksum: nil, content_type: nil}}
```

### Every callback, before and after

The changes above, callback by callback. The
[Services](services.md#writing-a-service) guide has a whole service as
1.0 expects it, and `AshStorage.Service.Conformance` checks one.

| Before | After |
|---|---|
| `@behaviour AshStorage.Service` | `use AshStorage.Service` |
| nothing | `capabilities(ctx)`, a list of the names in `AshStorage.Service` |
| `upload(key, data, ctx)` returning `:ok` or `{:ok, attrs}` merged into the blob | `upload(key, source, ctx)` returning `{:ok, %{}}` or `{:ok, %{state: map}}` |
| `ctx.expected_md5` | `source.checksum`, or `AshStorage.Service.Source.checksum(source, :md5)` |
| `ctx.filename`, `ctx.content_type`, set for `url/3` only | `options.filename`, `options.content_type` in `url/3` |
| `download(key, ctx)` returning the bytes; optional `stream_download(key, ctx)` | `stream(key, ctx, opts)` returning an enumerable |
| `delete(key, ctx)` | unchanged; `:ok` for a missing key is now required |
| `exists?(key, ctx)` | removed; `head/2` answers it |
| optional `head(key, ctx)` returning `%{etag:, content_md5:, byte_size:}` | required, returning `%{byte_size:, checksum:, content_type:}` |
| `url(key, ctx)` returning a string, options read from `ctx.service_opts` | `url(key, ctx, url_options)` returning `{:ok, url}` or an error; needs `:url` |
| `direct_upload(key, ctx)` returning a map | `direct_upload(key, ctx, request)` returning an `AshStorage.DirectUpload.Target`; needs `:direct_upload` |
| `upload_many/2`, `delete_many/2` | removed |
| `service_opts_fields/0` and options stored on the blob | removed; what a service keeps per blob goes into its state |
| errors as atoms or provider terms | `AshStorage.Error` exceptions |

## A `blob_id` is checked for a `has_one` too

What changed: given a `blob_id` for a `has_one_attached`,
`AshStorage.Operations.detach/3` and `AshStorage.Operations.purge/3`, and
the `detach_<name>` and `purge_<name>` actions, act only when the
attachment holds that blob. Otherwise they change nothing and return
`{:ok, []}`, as for a `has_many_attached` (#105). Before, a `has_one`
ignored the id and detached or purged the blob it held: a request to
remove a file that had been replaced meanwhile removed the new one.
Without `blob_id` nothing changes.

Who this affects: code that passes a `blob_id` for a `has_one_attached`.

What to do: nothing, when the id is that of the blob the record holds. To
remove whatever the attachment holds, leave `blob_id` out.

## `Plug.DiskServe` refuses options it does not know

What changed: `AshStorage.Plug.DiskServe` raises `ArgumentError` when it
is mounted with an option it does not know, naming it, with an option
given more than once, or without a `:root` that is a non-empty string
(#105). Before, it ignored a misspelt option without a word, and used the
first of two values given for one option.

Who this affects: mounts with an option that `DiskServe` does not take,
or with one given twice, as `[inline: :none] ++ opts` can make.
A mount that now raises for `secrets:`, or another spelling of `secret:`,
was serving without a signature until now: anyone who knew or guessed a
key could read the file under it, whatever its URL said. Check your logs
for requests to the mount without a `token` parameter.

What to do: fix the option. The options are `:root`, `:secret`,
`:max_lifetime_seconds`, `:inline`, `:content_type_fallback` and
`:cache_control`.

```elixir
# before: unsigned, since :secrets is not an option
forward "/files", AshStorage.Plug.DiskServe, root: "priv/storage", secrets: secret

# after
forward "/files", AshStorage.Plug.DiskServe, root: "priv/storage", secret: secret
```

## `Plug.Proxy` and `Plug.Redirect` are removed

What changed: `AshStorage.Plug.Proxy` and `AshStorage.Plug.Redirect` are
removed (#105), and so is the `:serve_by_key` capability, which said that
a service could serve a file from its key alone for them.
`AshStorage.Plug.Blobs` serves in their place: it finds the blob by its
row, from a signed URL that names the blob, and sends the file with the
headers of the row, `Content-Length` and `ETag` included, and answers
ranges; with `:redirect` it redirects to the service's URL instead (#116).

Who this affects: applications that mount either plug, and custom
services that grant `:serve_by_key`. What the `Plug.Blobs` mount does not
do: it has no unsigned form, and every URL expires; it is mounted on a
blob resource, not on a `{module, options}` tuple, and serves only keys
that a blob row has; it takes no `:content_type_fallback`, since the
content type comes from the row. A redirect is always `302`, as there is
no `:status`; a `HEAD` is answered from the row, not redirected; and a
download that the service's URL cannot force is `502`, logged, where
`Plug.Redirect` answered `403`.

What to do: mount `Plug.Blobs`, give the blob resource a
`signing_secret` and the mount's path as its `base_url`, and point the
URLs at it, with `serve_through :app` on the attachments or with
`AshStorage.Operations.blob_url/2`:

```elixir
# before
forward "/storage", AshStorage.Plug.Proxy,
  blob_resource: MyApp.Storage.Blob,
  service: :primary

# after
forward "/storage/blobs", AshStorage.Plug.Blobs,
  blob_resource: MyApp.Storage.Blob,
  inline: :images
```

For `Plug.Redirect`, do the same, and list the services whose blobs are
redirected. The service's URL lives no longer than the token, but at
least 60 seconds; see
[Redirecting to the service](serving.md#redirecting-to-the-service):

```elixir
# before
forward "/storage", AshStorage.Plug.Redirect,
  blob_resource: MyApp.Storage.Blob,
  service: :primary,
  inline: :images

# after
forward "/storage/blobs", AshStorage.Plug.Blobs,
  blob_resource: MyApp.Storage.Blob,
  inline: :images,
  redirect: [:primary]
```

```elixir
# the blob resource
blob do
  signing_secret fn -> Application.fetch_env!(:my_app, :blob_signing_secret) end
  base_url "/storage/blobs"
end

# the host: the URL calculations point at the mount
storage do
  serve_through :app
end
```

```elixir
# or a URL for one blob
{:ok, url} = AshStorage.Operations.blob_url(blob, serve_through: :app)
```

Links that should not expire, as an unsigned mount gave: make them with
a long `:expires_in`, on a mount without `:max_lifetime_seconds`. Such a
link lasts as long as the `signing_secret` does, so a rotation keeps the
old secret in the list, after the new one, for as long as the links
should work:

```elixir
{:ok, url} =
  AshStorage.Operations.blob_url(blob, serve_through: :app, expires_in: 10 * 365 * 86_400)
```

Links to an unsigned mount that were already handed out, in pages,
emails or stored text: keep a route at the old path, in the application,
that finds the blob by its key and redirects to a fresh URL. The route is
as open as the old mount was: whoever knows or guesses a key gets the
file.

```elixir
defmodule MyAppWeb.OldStorageController do
  use MyAppWeb, :controller

  require Ash.Query

  # in the router: get "/storage/*key", MyAppWeb.OldStorageController, :show
  def show(conn, %{"key" => segments}) do
    key = Enum.join(segments, "/")

    MyApp.Storage.Blob
    |> Ash.Query.filter(key == ^key and state == :stored)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %{} = blob} ->
        {:ok, url} = AshStorage.Operations.blob_url(blob, serve_through: :app)
        redirect(conn, external: url)

      {:ok, nil} ->
        send_resp(conn, 404, "Not Found")
    end
  end
end
```

Signed links to the old mount: nothing to do. They lived as long as
their token, an hour by default, and stop working with the mount.

Files that no blob row has: serve them from a plug of the application
that finds the service with `AshStorage.Services.fetch/3` and reads the
file with the service's `stream/3`, with whatever check the files need.

A custom service that grants `:serve_by_key`: remove it from
`capabilities/1`. The name is no longer a capability, and a service that
lists it raises `ArgumentError` at its first call that reads the
capabilities.

```elixir
# before
def capabilities(_ctx), do: [:logical_checksum, :serve_by_key, :url]

# after
def capabilities(_ctx), do: [:logical_checksum, :url]
```

See [Serving blobs through the application](serving.md#serving-blobs-through-the-application).

## Errors are structs of `AshStorage.Error`

What changed: the errors that `AshStorage.Operations`, the attach changes
and the jobs returned as atoms, tuples or strings are exceptions now
(#105), as the errors of the services already were. Each is an
`AshStorage.Error` exception or an Ash error, so an error that leaves an
action is reported inside the Ash error of its class, and none holds a
service's options or a value the caller sent other than a key or a name.

| Before | Now |
|---|---|
| `{:unknown_attachment, name}` from `ensure_variant/4` and `sign_blob_id/4` | `%AshStorage.Error.NotDeclared{resource: resource, kind: :attachment, name: name}` |
| `:error` from `prepare_direct_upload/3` for an unknown attachment | the same `NotDeclared` |
| `ArgumentError` "not an already existing atom" raised by `attach/4`, `detach/3`, `detach_all/3` and `purge/3` for an unknown attachment | the same `NotDeclared`, returned, and no action runs |
| a string "… has no attachment named …" from `attach_file/2` or `attach_blob/2` in an action | the same `NotDeclared`, inside `Ash.Error.Invalid` |
| `{:unknown_variant, name}` from `ensure_variant/4` | `NotDeclared` with `kind: :variant` |
| `:analyzer_not_configured` from `run_analyzer/3` | `NotDeclared` with `kind: :analyzer` and the name as a string |
| `:no_service_configured` for an attachment without a service | `%AshStorage.Error.UnknownService{reason: :not_configured}` |
| `:blob_id_required_for_has_many` from `detach/3`, `purge/3` and their actions | `Ash.Error.Changes.Required` on `:blob_id`, inside `Ash.Error.Invalid` |
| `:checksum_unverifiable` from `prepare_direct_upload/3` | `Ash.Error.Changes.InvalidArgument` on `:checksum` |
| `{:upload_expires_in_exceeds_expires_in, seconds}` from `prepare_direct_upload/3` | `InvalidArgument` on `:upload_expires_in` |
| `{:expires_in_exceeds_grace_period, seconds}` from `prepare_direct_upload/3` and `sign_blob_id/4` | `InvalidArgument` on `:expires_in`, the grace period in its message |
| `:actor_not_bindable` from `prepare_direct_upload/3` and `sign_blob_id/4` | `InvalidArgument` on `:bind_actor?` |
| `:blob_not_attachable` from `sign_blob_id/4` | `%AshStorage.Error.Invalid{reason: :not_attachable}` with the blob's key |
| `{:invalid_checksum, reason, value}` from `download/2` and `prepare_direct_upload/3` | `AshStorage.Error.Invalid`, reason `:malformed_checksum` or `:unknown_checksum_algorithm`, without the value |
| `:blob_not_found` from `run_analyzer/3`, and from an attach whose blob went away | `Ash.Error.Query.NotFound` on the blob resource |
| `:variant_in_progress` from `ensure_variant/4` | `%AshStorage.Error.VariantUnavailable{reason: :in_progress}`, with the source blob's id and the variant's name |
| what a transform returned as its error (a string, an exception or another term), or a string for a result the library refuses, from `ensure_variant/4`, an attach's eager variants and the `:generate_variant` job | `VariantUnavailable` with the reason `:transform_failed` and in `:detail` the text the variant's row keeps, as before: at most 500 characters. An exception the transform returned used to come back as it was, and from an attach inside `Ash.Error.Unknown`; it is this error now, inside `Ash.Error.Invalid` |
| a string "AshStorage removed the variant …" for an eager variant whose row went away during the attach | `Ash.Error.Changes.StaleRecord` on the blob resource, inside `Ash.Error.Invalid`; attaching the blob again makes the variant |
| `{:invalid_storage_key, reason, key}`, `:taken` included, from `AshStorage.Key.validate/1` and every attach | `%AshStorage.Error.Invalid{reason: reason, key: key}`; for a tenant, `reason: {:tenant, reason}` and no key |
| a string "… an attachment row still references it" from the `:purge_blob` action | `%AshStorage.Error.PurgeRefused{reason: :in_use}` with the blob's id, inside `Ash.Error.Invalid` |
| a string "could not delete the file …" from the `:purge_blob` action, and in the `errors` of `purge_marked/2`, `sweep/2` and `prune_variants/2` | `PurgeRefused` with the reason `:file_not_deleted`; the service's error and the key are in the log |
| a string "… it is no longer marked for purge" from the `:purge_blob` action | `Ash.Error.Changes.StaleRecord` on the blob resource, inside `Ash.Error.Invalid`; see below for the `:purge_blob` job |
| a string from `sweep/2` and `prune_variants/2` for a blob resource whose multitenancy differs from an attachment resource's | `%AshStorage.Error.Invalid{reason: {:tenancy_mismatch, detail}}` |
| a string from `prune_variants/2` for a listed host that cannot be loaded or is no storage host | `AshStorage.Error.Invalid` with the reason `{:host_not_loaded, detail}` or `{:not_a_storage_host, detail}` |

Who this affects: code that matches the values in the left column, and
code that rescues `ArgumentError` around `attach/4`, `detach/3`,
`detach_all/3` or `purge/3`. Such a match no longer matches: the error
falls through to whatever clause handles any other error, and a rescue no
longer catches anything, since the call returns the error.

A blob that is put back to `:stored` while its `:purge_blob` job is on
its way, as an attach puts back a variant that `prune_variants/2` marked,
is kept. Put back before the job reads it, the blob no longer matches the
trigger's `where`, and AshOban cancels the job, as before. Put back after
that read, the job used to purge it, and the attach that put it back had
already succeeded: an eager variant was then gone. Now the action, run as
that job, refuses a blob that is not `:purging` with `StaleRecord`, and
AshOban cancels the job. Called any other way, the action still purges a
`:stored` blob it is given.

What to do: match the module, and the fields where you need them:

```elixir
case AshStorage.Operations.ensure_variant(post, :cover, :thumb) do
  {:ok, variant} -> {:ok, variant}
  {:error, %AshStorage.Error.NotDeclared{kind: :variant}} -> {:error, :no_such_variant}
  {:error, error} -> {:error, error}
end
```

An attachment's name can be given as an atom or a string to every
function of `AshStorage.Operations` that takes one, as `attach/4`,
`detach/3`, `detach_all/3` and `purge/3` took it before; a string that
names no attachment is `NotDeclared` with the string as `name`, and makes
no atom.

## Internal modules and functions are hidden

What changed: modules and functions that only the library calls are
internal now, and no longer in the documentation (#105). They are named
here without links, since they have no page. They still exist and can
still be called, but 1.x may change or remove them without
notice.

| Internal now | What to do instead |
|---|---|
| AshStorage.resolve_key/3 and AshStorage.resolve_variant_key/1 | nothing: the attach calls them. To check what a `path` function returns, use `AshStorage.Key.validate/1` |
| AshStorage.Changes.AttachBlob | `change attach_blob(:name, argument: :arg)`, from `AshStorage.Changes.Builtins`, which documents what the change does |
| AshStorage.BlobResource.Changes.CompleteAnalysis, GenerateVariant, PurgeFile, RunPendingAnalyzers and Sweep, and AshStorage.BlobResource.Calculations.Sweepable | run the generated actions and calculation by name, as `AshStorage.BlobResource` documents them; nothing names these modules |
| AshStorage.AttachmentResource.BelongsToResource and AshStorage.AttachmentResource.Host | declare `belongs_to_resource` and `host` in the DSL; read hosts with `AshStorage.Info.record_type/1` |
| AshStorage.AttachmentDefinition, AshStorage.AnalyzerDefinition, AshStorage.VariantDefinition and AshStorage.ServiceDefinition | read definitions through `AshStorage.Info` and `AshStorage.Services`. Of an attachment's definition, `name`, `type`, `service`, `dependent`, `max_size`, `content_types` and its variants' and analyzers' `name` are stable; `AshStorage.Info` lists them. Match on fields, not on the struct's module |

Who this affects: code that calls one of these, matches on one of the
structs by its module, or names a module in an action's `change`.

What to do: as the table says. The script in "Variant digests are computed differently"
calls VariantDefinition.digest/1 and normalize/1, which stay callable
for it; run it once, during the upgrade.
