# Storage keys

A storage key is the name a file has inside its storage service: the path under
the Disk service's root, or the object name in a bucket or container. AshStorage
chooses the key once, when a file is attached or a direct upload is prepared,
and stores it on the blob record. It is never worked out again. Every later
read, URL and delete uses the stored key.

## How a key is chosen

- By default the key is `AshStorage.generate_key/0`, a random 56-character hex string, and the extension of the file's type, such as `.jpg`. See [Extensions](#extensions).
- When the action has a tenant, the key is `<tenant>/<generated key>`, with the extension. See [Tenant prefixes](#tenant-prefixes).
- When the attachment has a `path` function, the key is what that function returns, with the extension if it has none, and the tenant is not added.
- A variant is stored next to its source: its key is the source's key with the last segment replaced by a new generated key, and it ends in the extension of the variant's type.

## Extensions

A new key ends in the extension of the file's content type, so that a
server that knows only the key, such as a web server, a CDN or an unsigned
`AshStorage.Plug.DiskServe` mount, can tell the type. The extension comes
from the content type, not from the filename:

| Content type | Key |
|---|---|
| `image/jpeg` | `3f9a….jpg` |
| `text/plain; charset=utf-8` | `3f9a….txt` |
| `application/octet-stream`, none, or a type the `MIME` library does not know | `3f9a…` |

`AshStorage.Key.extension/1` returns the extension for a type. For a type of
your application, register the extension with
`config :mime, :types, %{"application/x-my-type" => ["mine"]}`; see the `MIME`
documentation.

Files stored before keys had extensions keep their keys.

## The rules

A key is made of segments separated by `/`, and a segment may contain only
ASCII letters, digits, `.`, `_` and `-`, and must not end with `.`.

`AshStorage.Key.validate/1` checks every key after it has been chosen, before
anything is uploaded and before a blob record is created. A key must:

- be between 1 and 1024 bytes long;
- contain only `A-Z`, `a-z`, `0-9`, `.`, `_`, `-` and the separator `/`;
- be relative, with no `/` at the start or the end;
- have no empty segment (`a//b`), no `.` segment and no `..` segment.

These characters need no encoding in a URL, a file name or an object name, so a
key means the same to every service and plug. Everything else is rejected:
spaces, `~`, `%`, `?`, `#`, `:`, `@`, `+`, backslashes, control characters and
every non-ASCII character. A key that breaks a rule is rejected. It is never
rewritten into a valid one. The extension that is added to a key counts towards
its length.

A rejected key fails the operation with `AshStorage.Error.Invalid`, whose
`:reason` says why and whose `:key` is the key, for example
`%AshStorage.Error.Invalid{reason: :parent_segment, key: "../etc/passwd"}`.
`AshStorage.Operations.prepare_direct_upload/3` returns it in an `:error`
tuple. An attach action returns it inside `Ash.Error.Invalid`. Nothing has
been stored at that point.

The 1024 bytes are the limit of S3 and of Azure Blob Storage. A service's own
`:prefix` option is added in front of the key and counts towards the service's
limit. The Disk service is also bound by the file system, usually 255 bytes for
each segment.

The keys of files that are already stored are not checked again. A file whose
key has other characters is read, served and purged as before; whether a URL
for such a key works depends on the service and the client, as it always did.
No new file can be stored under such a key.

## Choosing keys with `path`

The option is [`path`](../dsls/DSL-AshStorage.md#storage-has_one_attached-path) in the DSL reference.

```elixir
has_one_attached :avatar do
  path fn _ctx, _changeset ->
    "avatars/#{AshStorage.generate_key()}"
  end
end
```

The function receives the service context (with `ctx.actor`, `ctx.tenant` and
`ctx.resource`) and the changeset of the action, and returns the key. When the
last segment of that key has no extension, the one of the file's content type is
added: the key above becomes `avatars/3f9a….jpg` for a JPEG. A key that ends in an
extension is left as it is.

- **Make it unique.** A key names one file on a service. A key another blob
  of the tenant already uses is refused with
  `AshStorage.Error.Invalid`, reason `:taken`, before anything is uploaded, so a fixed
  key such as `"avatars/#{user_id}"` works for the first file only: replacing
  it would need the same key twice. End the key with
  `AshStorage.generate_key/0` unless the rest is already unique for each file.
  The blob row is created before the upload, so another attach that takes
  the key between that check and the insert is refused too, before anything
  is uploaded. Inside a transaction you opened, the refused insert rolls that
  transaction back instead, with the blob resource's identity error on
  `key`.
- **Put the tenant in it.** The check is per tenant, but the service's key
  space is shared by every tenant: the same key in a second tenant is
  accepted, and its upload overwrites the first tenant's file. Under
  multitenancy, build the key from `ctx.tenant`, as the default key does.
- **Build it from values you control.** Ids, slugs and
  `AshStorage.generate_key/0` are in the allowed set. A value that comes from a
  user, such as a file name, usually is not, and it is not cleaned for you. See
  [Values from user input](#values-from-user-input).
- **A key is fixed once it is written.** Changing the function later affects
  new files only.
- **Test it.** `AshStorage.Key.validate/1` returns `:ok` or the error for any
  value, so a test can check what your function returns.

### Direct uploads pass no changeset

`AshStorage.Operations.prepare_direct_upload/3` chooses the key before any
action runs, so it calls the `path` function with `nil` in place of the
changeset. A function that reads `changeset.data` or `changeset.tenant` raises
there. For an attachment that is used both ways, build the key from the
context, which is filled in both cases:

```elixir
path fn ctx, _changeset -> "#{ctx.tenant}/covers/#{AshStorage.generate_key()}" end
```

or give the function a clause for `nil`:

```elixir
path fn
  ctx, nil -> "incoming/#{ctx.tenant}/#{AshStorage.generate_key()}"
  _ctx, changeset -> "posts/#{changeset.data.id}/#{AshStorage.generate_key()}"
end
```

Both examples assume a tenant. An empty value in an interpolation leaves an
empty segment or a leading `/`, and such a key is rejected.

### Values from user input

A file name such as `Résumé (final).pdf` is not a valid segment, and it is
rejected, not rewritten. The simplest answer is to leave the file name out of
the key: the blob record keeps it in `filename`.

If you want it in the key, make it safe yourself, and put the generated key
into the same segment, so that the segment is unique and never empty, `.` or
`..`:

```elixir
safe = filename |> String.replace(~r/[^A-Za-z0-9._-]+/, "-") |> String.trim_trailing(".")
"uploads/#{AshStorage.generate_key()}-#{safe}"
```

This turns `Résumé (final).pdf` into `R-sum-final-.pdf`. Different names can
give the same result, which is why the generated key stays in.

## Tenant prefixes

Without a `path` function, the tenant becomes the first segment of the key. It
is converted with `Ash.ToTenant` and `to_string/1`, and the result has to be one
valid segment. UUIDs, integers and names such as `org_42` are.

A tenant with any other character is rejected with
`AshStorage.Error.Invalid` with the reason `{:tenant, reason}` and no key:
`"acme/eu"` (the reason is `{:tenant, :separator}`), `"org:123"`, an email
address or a name with a space (`{:tenant, :invalid_character}`). It is not split, encoded or cleaned. For such tenants,
give the attachment a `path` function that maps the tenant to a valid segment.
An id or a slug that the tenant already has is best. Otherwise encode it, so
that two tenants never share a prefix:

```elixir
has_one_attached :avatar do
  path fn ctx, _changeset ->
    tenant = ctx.tenant |> Ash.ToTenant.to_tenant(ctx.resource) |> to_string()
    "#{Base.url_encode64(tenant, padding: false)}/#{AshStorage.generate_key()}"
  end
end
```

`"org:123"` becomes `b3JnOjEyMw`. Encoding does not hide the tenant. A tenant
whose only problem is `/` can also be used as it is, which keeps the `/` as a
directory level: `"#{ctx.tenant}/#{AshStorage.generate_key()}"`.

## Keys are not secrets

A key appears in URLs (the serving plugs address a file by its key), in logs
and in error terms. With the default layout the tenant is part of it.

- Do not put anything into a key that the people who receive the URL must not
  see: an email address, an internal customer name, a sequential id that lets
  others be guessed.
- Do not rely on a key being hard to guess to protect a file. Use signed URLs
  (the `:secret` of the plug and the `:url_secret` of the Disk service) or your own
  authorization in front of the mount.

## Keys in requests

`AshStorage.Plug.DiskServe` takes the key from the request path. It answers
`404`, without reading a file, for a key that is empty, contains a control
character, starts with `/` or `\`, or has a `..` segment. It does not apply the
other rules, so files stored before the rules existed can still be served. It
takes the whole request path below the mount as the key and resolves it with
the same code as the Disk service, under its own `:root`, so it serves only
what the service would read. `AshStorage.Plug.Blobs` takes no key from the
request: it reads the key from the blob's row.

While a key is resolved, a symbolic link in any segment, the last one included,
is followed only when its target is a relative path that stays inside the root.
A link whose target is an absolute path, even one inside the root, or that
climbs above the root makes the key unresolvable: `AshStorage.Plug.DiskServe`
answers `404` and the Disk service returns `{:error, :einval}`. Chains of links
are resolved one link at a time, and the root itself may be a link. Two things
are not covered: hard links, which cannot be told apart from the file they
point to, and a link that is swapped in between the check and the read, by a
process that can write to the root.
