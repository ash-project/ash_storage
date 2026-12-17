# Serving files

This guide covers where the URLs of attachments point, the plugs that
serve stored files over HTTP, the response headers they send, and how to
choose what may render in the browser.

## Two ways to serve

The URL calculations, `<name>_url`, `<name>_urls` and the attachment
resource's `url`, point either at the service or at the application:

- **Through the service**, `serve_through :service`, the default: the URL
  the blob's service makes, such as a presigned S3 or Azure URL or a URL of
  `AshStorage.Plug.DiskServe` for Disk with `:base_url`. The browser
  fetches the file from there.
- **Through the application**, `serve_through :app`: a signed URL under
  the blob resource's `base_url`, which `AshStorage.Plug.Blobs` answers by
  reading the blob's row and streaming the file from its service. See
  [Serving blobs through the application](#serving-blobs-through-the-application).

Declare `serve_through` in the `storage` section for every attachment of a resource,
and on an attachment to override the section:

```elixir
storage do
  serve_through :app

  has_one_attached :avatar
  has_one_attached :export, serve_through: :service
end
```

| Declared | The blob's service grants `:url` | The calculations return |
|---|---|---|
| `:app` | either | the application URL |
| `:service`, or nothing | yes | the service's URL |
| `:service`, or nothing | no | the application URL when the blob resource has a `base_url`; else the calculation fails with `AshStorage.Error.Unsupported` |

So a service that makes no URLs, such as Disk without `:base_url` or a
custom service that does not grant `:url`, is served through the
application once the blob resource has a `base_url` and the plug is
mounted, with no `serve_through`. An application URL needs the blob
resource's `base_url` and `signing_secret`; without either, the
calculation fails with `AshStorage.Error.Invalid`, for every record it is
loaded on. An application URL from a calculation carries no
disposition, so the mount's `:inline` list decides, and it is valid for
the blob resource's `app_url_lifetime`. For a download link or another
lifetime, call `AshStorage.Operations.blob_url/2` with
`serve_through: :app`: it takes a blob, does not read the attachment's
`serve_through`, and without the option returns the service's URL where
the service makes one.

How to choose. Through the service, a download does not pass through
the application. Through the application, the browser sees only the
application's host, a service without URLs can serve, and the response
headers come from the blob's row and the mount, not from the service;
each download passes through the application and, on S3 and Azure,
holds a connection of the service's read pool while it lasts (see
[Serving blobs through the application](#serving-blobs-through-the-application)).
Either way, a URL is not checked against who fetches it (see
[Reads](authorization.md#reads)).

Variant URLs, `<name>_<variant>_url` and `<name>_<variant>_urls`, point
where the attachment's URLs point, by the same table. Through the
application they lead to the variant, which the first request to it
generates (see
[Variants through the application](#variants-through-the-application));
at the service they are `nil` until the variant is ready. Loading them
generates nothing; see [Variants](variants.md#loading-variant-urls).

Rows of files uploaded directly before 1.0 can hold a `byte_size` that the
client declared and nothing checked. One such row recorded `0`, from an
upload that declared no size: `Plug.Blobs` serves it as an empty file,
`200` with `Content-Length: 0`. The plug sends the row's size as
`Content-Length`, so any such file is cut at that size when it is
longer, its response fails part-way when it is shorter, and an empty one
gets `502`; the plug logs each with the blob's id. Check such rows
before serving them through the application. Correcting such a row
does not change its `ETag`, which is the row's checksum when it has one
and does not depend on the size: a client that kept a copy and asks
again with that `ETag` in `If-None-Match` gets `304`. A row without a
checksum has no `ETag`.

## The plugs

- `AshStorage.Plug.DiskServe` serves files written by `AshStorage.Service.Disk`, using `send_file`.
- `AshStorage.Plug.Proxy` reads a file from any service and sends it through your application as it reads it, without `Content-Length`. See [How `Plug.Proxy` sends a file](#how-plug-proxy-sends-a-file).
- `AshStorage.Plug.Redirect` redirects to the service's own URL for the file.
- `AshStorage.Plug.Blobs` serves a blob, found by its row, at a signed URL
  from the URL calculations or `AshStorage.Operations.blob_url/2`. See
  [Serving blobs through the application](#serving-blobs-through-the-application).

`Plug.Proxy` and `Plug.Redirect` are mounted on a `{module, options}`
tuple, or on a service the blob resource declares, by name:

```elixir
forward "/storage", AshStorage.Plug.Proxy,
  blob_resource: MyApp.Storage.Blob,
  service: :primary
```

A name is resolved on each request, so a definition in runtime
configuration is seen. The service must grant `:serve_by_key`, which says
that a file can be read from its key alone; the bundled services grant it,
and a Mirror when every child does; a service that needs a blob's state to
read a file does not. `Plug.Redirect` also needs `:url`. A definition with
`:tenant_opts` is refused, since a request has a key and no tenant. A
mount that breaks one of these raises `ArgumentError`, in `init/1` where
its options show it, else on each request.

The first three serve by storage key and do not look up the blob. The blob's recorded 
`content_type` and `filename` are used only where they reach the plug in the 
request: `AshStorage.Service.Disk` puts them in the URLs it builds, in the 
signed token when it has a `:secret` (see [Signed URLs](#signed-urls)) and the 
filename as `?filename=` otherwise.

## How `Plug.Proxy` sends a file

`Plug.Proxy` sends a file as the service reads it, a chunk at a time, with
no `Content-Length`; over HTTP/1.1 the response is chunked. The first chunk
is read before the response starts, so a missing file is still `404` and a
failure up to then `502`. A failure after it leaves the response
incomplete. Under Bandit 1.15.0 with curl 8.7.1, with a service that failed
after two chunks of three, the connection closed at once over HTTP/1.1,
and curl reported `transfer closed with outstanding read data remaining`.
Over HTTP/2 the stream was neither ended nor reset: curl reported
`Transferred a partial file` only when the connection closed, 60 seconds
later in the run. The file never looked complete over either. An HTTP/1.0
request is answered without chunking, its body ended by the close, so a
failure in the middle ends the file early and cleanly; a proxy in front of
the application that speaks HTTP/1.0 to it passes such a file on as
complete. This was not run behind Cowboy.

On S3 and Azure each download holds one connection of the service's read
pool until the client has the file, and for as long as the server waits
on a client that stopped reading. Under Bandit 1.15 on a local machine,
a client that stopped reading held the stream about 30 seconds over
HTTP/1.1 and about 45 seconds over HTTP/2, where Bandit waited 15
seconds more. The 30 seconds are `send_timeout: 30_000` with
`send_timeout_close: true`, the default of Thousand Island's TCP
transport, which carries Bandit's connections; Bandit sets neither. With
`:read_pool_size` downloads open, further reads of that service wait
`:read_pool_timeout` and fail with `AshStorage.Error.Unavailable`: the
plug answers `502`, and whole reads such as analyses and variants fail
too. Uploads, `head/2` and deletes are not held up. On an unsigned mount
anyone can hold the read pool; raise `:read_pool_size`, sign the mount,
or serve by redirect.

## Serving blobs through the application

`AshStorage.Plug.Blobs` serves the blobs of one blob resource. Mount it,
and give the blob resource a `signing_secret` and the same path as its
`base_url`:

```elixir
# router
forward "/storage/blobs", AshStorage.Plug.Blobs,
  blob_resource: MyApp.Storage.Blob,
  inline: ["image/png", "image/jpeg", "application/pdf"]

# blob resource
blob do
  signing_secret fn -> Application.fetch_env!(:my_app, :blob_signing_secret) end
  base_url "/storage/blobs"
  app_url_lifetime {10, :minute}
end
```

`base_url` is a path, or an absolute URL such as
`"https://files.example.com/storage/blobs"` when the plug answers on
another host. A `base_url` in the application's configuration for the
blob resource wins over the one in the section, so that the host can
differ between environments:

```elixir
config :my_app, MyApp.Storage.Blob, base_url: "https://files.example.com/storage/blobs"
```

The plug needs the `signing_secret`: without one `init/1` raises, which
under a Phoenix router is on each request to the mount. It does not need
`base_url`, which only the URLs use.
`AshStorage.Operations.blob_url/2` makes a URL:

```elixir
{:ok, url} = AshStorage.Operations.blob_url(blob, serve_through: :app)
# "/storage/blobs/v1.<payload>.<signature>/report.pdf"
```

A URL is `<mount>/<token>/<name>`: the token is an `AshStorage.Token` of
the purpose `serve_blob`, signed with the `signing_secret`, which names
the blob, its blob resource and its tenant, and when asked for one, a
disposition. The last segment is the blob's filename, for people and
logs; the plug does not read it, and a filename of `.` or `..` is `_`
there. A URL is valid for the blob resource's `app_url_lifetime`, an
hour by default, unless `:expires_in` says otherwise. A mount's
`:max_lifetime_seconds` has to allow at least that long, and `init/1`
raises when it does not, which under a Phoenix router is on each request
to the mount; a URL made with a longer `:expires_in` gets `403`. The
token is in the path, not in a query, so that a cache keys on it and a
relative link beside it keeps it. It also ends up in request logs, for
as long as it is valid.

Whoever holds a URL can fetch the file until it expires: the plug does
not ask who is fetching. A request:

| Request | Answer |
|---|---|
| a method other than `GET` and `HEAD` | `405` |
| no token below the mount, or more than a name after it | `404` |
| a token that does not verify, has expired, was issued for longer than `:max_lifetime_seconds`, or names another blob resource | `403` |
| a blob that is missing in the token's tenant, or not `:stored` | `404` |
| a blob whose service cannot be resolved | `502`, logged |
| an `If-None-Match` that matches the `ETag`, or is `*` | `304` |
| a `Range` on a `GET` that cannot be satisfied, such as one that starts past the end | `416` with `Content-Range: bytes */<size>` |
| a service that has no file for the blob | `404`, logged |
| any other error of the service before the first chunk | `502`, logged |
| a file that is empty where the row has a size | `502`, logged |

`403`, `404`, `416`, `500`, `502` and `503` carry
`Cache-Control: no-store` and a body that names only the status; the
detail of an error is logged. An exception is raised to the server,
which answers it.

The blob is read as the library reads it, without authorization and
whatever the blob resource's primary read is.

The headers come from the blob's row, not from the URL: the content
type, `Content-Disposition` with the filename, `Content-Length` from its
`byte_size`, `ETag` from its checksum when it has one,
`X-Content-Type-Options: nosniff` and
`Cache-Control: private, no-cache`. A browser may keep the file and asks
again with the `ETag`, which gets `304` while the blob is the same; a
shared cache does not keep what a signed URL returned. They also carry
`Referrer-Policy: no-referrer`: the token is in the path, and a document
shown in the page would otherwise hand its URL to whatever it links to.
The mount's `:inline` list decides what renders in the page; a URL can
ask for a download, never for inline. A `HEAD` is answered from the row,
without asking the service.

When the service grants `:range` and the row has a `byte_size`, the
response says `Accept-Ranges: bytes`, and one range on a `GET`,
`bytes=first-last`, `bytes=first-` or `bytes=-length`, is answered with
`206` and `Content-Range`. Several ranges, a service without `:range`,
and any range of an empty file get the whole file with `200`. An
`If-Range` is honoured against the `ETag`; a date never matches, since
the plug sends no `Last-Modified`. A `HEAD` weighs neither `Range` nor
`If-Range`: it gets `200` with the whole length. `If-Match` and
`If-Unmodified-Since` are not weighed.

The body is sent as the service reads it. A failure of the service after
the first chunk, and a file that ends before the row's `byte_size`, leave
the response incomplete, so a client gets fewer bytes than
`Content-Length` announced and never a file that looks complete; the
second is logged with the blob's id. A file that runs past its
`byte_size` is cut there and logged. Under Bandit 1.15.0 with curl 8.7.1,
with a file of three chunks of 64 KiB that failed after two, the
connection closed at once over HTTP/1.0 and HTTP/1.1: curl reported
`transfer closed with 65536 bytes remaining to read`, and Req, over
HTTP/1.1, returned `%Req.TransportError{reason: :closed}`. Over HTTP/2
the stream was neither ended nor reset, and curl reported
`Transferred a partial file` only when the connection closed, 60 seconds
later in the run. A file that ended after two chunks gave the same. This
was not run behind Cowboy.

On S3 and Azure each download holds one connection of the service's read
pool, as through `Plug.Proxy` (see
[How `Plug.Proxy` sends a file](#how-plug-proxy-sends-a-file)): whoever
holds valid URLs can hold the pool. Raise `:read_pool_size`, or keep
`app_url_lifetime` short, or redirect.

### Redirecting to the service

With `:redirect`, a `GET` for a blob whose row names one of the listed
services gets `302` to the service's URL, and the browser fetches the
file from the service:

```elixir
forward "/storage/blobs", AshStorage.Plug.Blobs,
  blob_resource: MyApp.Storage.Blob,
  inline: :images,
  redirect: [:primary]
```

A blob of another service is sent as above. `init/1` raises for a name
the blob resource does not declare; it does not ask what the service
grants, since `config/runtime.exs` may change its definition.

The URL is the token's, carried on: the plug reads the row, checks the
token and decides the disposition as it does for a file it sends, from
the row's content type and filename, the mount's `:inline` and a
download the token asks for, and passes the decision to the service's
`url/3` as an `AshStorage.Service.UrlOptions`. A redirected file does not
pass through the application, and holds no connection of the read pool.

| Request | Answer |
|---|---|
| a blob of a listed service | `302` to the service's URL |
| a download, and a service that does not grant `:url_disposition` | `502`, logged |
| a type in `:inline`, and a service that does not grant `:url_disposition` | `302`; the service sends the file with the headers stored on it |
| a service that does not grant `:url` | `502`, logged |
| a service that gives no URL within the limit, as Azure with a configured SAS token | `502`, logged |
| a service whose `url/3` gives an error, or something other than a URL | `502`, logged |
| a service that has no file for the blob | `404`, logged |
| an `If-None-Match` that matches the `ETag`, or is `*` | `304`, before any redirect |
| a `HEAD` | `200` from the row, as above, without a redirect |
| a `Range` | `302`; the service answers the range, and the plug sends no `416` |

A service that cannot redirect as asked is never answered with the
file instead: the answer is `502`, and the log names the blob's id and
the capability that is missing or the error, never the URL or the token. A download
over S3 or Azure without `presigned: true`, or over Disk without
`:secret`, is such a case, since the object would be served with the
headers stored on it; an allowed type is redirected over any service
with `:url`, and that origin, the bucket's host or a domain in front of
it, must then not be one your application trusts.

The redirect carries `Cache-Control: no-store`,
`Referrer-Policy: no-referrer` and no `ETag`, so that no cache keeps the
service's URL in place of the application's.

A service's URL that expires does not outlive the token, but it lives at
least 60 seconds: the plug passes what is left of the token, or 60
seconds when less is left, as the `expires_in` of the URL options, and
the service gives the shorter of that and its own `:expires_in`, or no
URL. So a file can be fetched for up to a minute after the token
expired. Whoever gets the service's URL can use it without the
application until it expires: the plug is not asked again. S3 and Azure
with `presigned: true`, and Disk with `:secret`, sign the lifetime into
the URL. Azure with `presigned: true` and a configured SAS token cannot:
the token lives as it was made, and often covers the whole container, so
it gives no URL and the redirect is `502`.

A service whose URL is a lasting one, an unsigned URL or a public
object's, gives that lasting URL to whoever is redirected: S3 and Azure
without `presigned: true`, and Disk without `:secret`. Whoever has seen
it once can fetch the file for as long as it is stored, whatever the
token said.

For a variant, the plug finds, waits for or generates the variant as
below, and redirects by the variant's row.

A page that fetches the URL by script, rather than in a link or an
`<img>`, follows the redirect to the storage origin, which must then
allow the page's origin with CORS.

### Variants through the application

A URL can name a variant of a blob: its token names the source blob,
and the host resource, the attachment and the variant that declare it.
The variant URL calculations give such URLs where the attachment's URLs
go through the application, valid for the blob resource's
`app_url_lifetime`. For such a URL the plug reads the source blob as
above, then:

| Step | Answer |
|---|---|
| the host, the attachment or the variant is not declared any more | `404` |
| the source's service cannot be resolved | `502`, logged, as for the blob |
| the variant does not accept the source's content type | `404` |
| the variant is ready | the variant's file, with the headers of the variant's row, as above |
| the variant failed and is not due again, or is not applicable to the source | `404` |
| another call is generating it | the request waits, reading the row every 250 ms, for up to `:variant_wait_seconds` (15 by default); then `503` with `Retry-After: 5` |
| no call has generated it | the request generates it, then sends it; a source whose service has no file for it is `404`, logged, as for the blob, another failure `500`, logged, and the variant is `:failed` |

The declaration is looked up among the hosts of the blob resource's
attachment resources, by name; no atom is made from the token. A wait
holds no lock and no transaction open. A variant that becomes ready
during the wait is sent; one that fails is `404`; one whose row goes
away is generated by the request, within the same wait. A source that
goes while the request waits or generates is `404`, as a missing blob
is. A failed variant
is tried again by a request once the blob resource's `variant_timeout`
has passed since the failure. A `HEAD` runs the same steps, since it has
to report the variant's length. The variant is generated as the
library's calls run, in the token's tenant and without an actor, whatever
its `generate` mode: for `:eager` and `:oban` the request normally finds
it ready, and when a job has not run yet the request generates it and
the job finds nothing to do.

The first request for each variant runs the transformation in the
request's process, and the client waits for it. A transformation that
takes long belongs in `generate: :eager` or `generate: :oban`. When that
process dies before the variant is ready, as when the server stops it
because the client left, the variant is given up, and the next request
generates it at once.

## Keys from the request

The key-only plugs take the storage key from the request path and answer `404`, without
calling the service, for a key that could reach outside the store: an empty
key, one with a control character, one that starts with `/` or `\`, and one
with a `..` segment. See [Storage keys](storage-keys.md).

## Defaults

`AshStorage.Plug.DiskServe`, `AshStorage.Plug.Proxy` and `AshStorage.Plug.Blobs`
apply these defaults to the file response:

- send `X-Content-Type-Options: nosniff` on every response, so the browser uses the declared type;
- send every file with `Content-Disposition: attachment` unless its content type is allowed to render inline (by default none is);
- answer only `GET` and `HEAD`, and `405 Method Not Allowed` otherwise. Answer CORS preflight requests before the mount if you need them.

`AshStorage.Plug.Redirect` sends `nosniff` and answers only `GET` and `HEAD` 
too, but the file is served by the storage service; see [Redirects](#redirects) 
for where the disposition is enforced.

## Allowing inline rendering

The `:inline` option on the mount lists the content types that may render in the browser:

```elixir
# Nothing renders inline (the default)
forward "/files", AshStorage.Plug.DiskServe, root: "priv/storage", inline: :none

# image/png, image/jpeg, image/gif and image/webp
forward "/files", AshStorage.Plug.DiskServe, root: "priv/storage", inline: :images

# The images above and application/pdf
forward "/files", AshStorage.Plug.DiskServe, root: "priv/storage", inline: :documents

# An explicit list
forward "/files", AshStorage.Plug.DiskServe, root: "priv/storage", inline: ["image/png", "text/plain"]
```

> #### SVG and PDF are not the same risk {: .warning}
>
> `image/svg+xml`, `text/html` and XML types are documents: they can run script 
> in the origin that serves them, with access to that origin's cookies and 
> pages. They are in no built-in set.
>
> List them only for content you fully control. A PDF opens in the browser's 
> own viewer and runs no script in your origin, which is why `:documents` 
> includes it.

## How the content type is chosen

The plugs use the first of these that gives a type:

| Mount | Sources, in order |
|---|---|
| signed, any plug | the token's content type, the extension of the token's filename, the key's extension |
| unsigned `Plug.DiskServe` | the extension of `?filename=`, the key's extension |
| unsigned `Plug.Proxy` or `Plug.Redirect` | the key's extension |

When none gives a type, the mount's `:content_type_fallback` is used (default
`"application/octet-stream"`). A malformed or generic declared type, such as
`application/octet-stream`, is skipped.

On a signed mount the issuer chooses these values: `AshStorage.Service.Disk`
signs the blob's recorded content type and filename, so `:inline` also works
for generated keys, which have no extension. The recorded type is what the
uploader declared; `nosniff` keeps the browser from reading the file as
anything else, and the mount's `:inline` list still decides what renders.

On an unsigned mount, generated keys have no extension, so on a `Plug.Proxy` or
`Plug.Redirect` mount `:inline` only takes effect for keys with a recognisable
extension, or through `:content_type_fallback` on a mount that holds one kind
of file.

On an unsigned `Plug.DiskServe` mount the `filename` parameter is chosen by
whoever makes the request. With an allowlist that only means choosing between a
download and a type you declared safe. But if you list an active type such as
`text/html` or `image/svg+xml` in `:inline` on such a mount, every file on it
can be requested as that type. Sign the URLs of such a mount.

## Request parameters

On an unsigned mount:

- `?disposition=attachment` forces a download. Any other value is ignored.
- `?filename=` sets the download name, and on `Plug.DiskServe` its extension
  chooses the content type (see above). The Disk service adds it to every
  unsigned URL for which it knows the blob's filename.

A requester can change these, but cannot make a response render inline. On a
signed mount both parameters are ignored: the token carries the disposition and
the filename. In both cases quotes, backslashes, control characters and path
separators are removed from the filename, and non-ASCII names are encoded per
RFC 6266.

## Signed URLs

A mount with a `:secret` serves only requests with a valid `token` parameter,
as `AshStorage.Token.signed_url/4` and the Disk service (with the same
`:secret`) build them:

    /files/covers/3f9a?token=v1.<payload>.<signature>

The token is signed with HMAC-SHA256 and covers the storage key, the expiry
and, when the issuer sets them, the disposition, the filename and the content
type. The mount answers `403 Forbidden`, and tells nothing more, when the token
is missing, malformed, signed with another secret, made for another purpose or
another key, or expired, or when any part of it was changed. A key that could
reach outside the store gets `404` before the token is checked.

- The mount and the service that signs its URLs must have the same secret.
- A token is not bound to a mount: it is valid on every mount that shares the
  secret. Give mounts with different policies different secrets.
- The token is a bearer credential in the query string. Anyone who has the URL
  can use it until it expires, and query strings end up in logs and browser
  history. Keep `expires_in` short.

### Secrets

The `:secret` of a mount and of the Disk service is one of:

- a binary of at least 32 random bytes, for example from
  `:crypto.strong_rand_bytes(32) |> Base.url_encode64()`;
- a list of binaries: URLs are signed with the first and accepted with any;
- a zero-arity function or a `{module, function, args}` tuple that returns one
  of the above. It is called on every request and every signed URL.

A mount checks the shape of `:secret` in its `init/1` and raises
`ArgumentError` for anything else. `Plug.Builder` and `Plug.Router` call
`init/1` when they are compiled; a Phoenix router's `forward` calls it on every
request. A function or MFA is not called by `init/1`. It is called when a
request carries a token, and if it returns anything else, such as `nil` from an
unset environment variable, that request raises. A request without a token gets
`403` without calling it. Either way the mount does not become unsigned.

Only leaving out `:secret`, or a `:secret` that is `nil`, makes a mount
unsigned. So when the variable is not set,
`secret: System.get_env("STORAGE_SECRET")` leaves the mount unsigned, and it
serves every file without a token. Use a function or an MFA for a value read at
runtime: it raises instead.

In a Phoenix router the options of `forward` are evaluated when the router is
compiled. A literal or `System.get_env/1` there is fixed at compile time, and
an anonymous function does not compile, because the options must be stored in
the compiled router. Read the secret at runtime with an MFA or a remote
function capture such as `&MyApp.Secrets.storage/0`, which both work there:

```elixir
forward "/files", AshStorage.Plug.DiskServe,
  root: "priv/storage",
  secret: {MyApp.Secrets, :storage, []}
```

```elixir
defmodule MyApp.Secrets do
  def storage, do: Application.fetch_env!(:my_app, :storage_secret)
end
```

Give the Disk service the same MFA or capture. An anonymous function, such as
`fn -> ... end`, works only where the options are built at runtime.

To rotate a secret without breaking the URLs that are out:

1. add the new secret after the old one, `[old, new]`, on every mount, so both
   are accepted;
2. put the new one first, `[new, old]`, on the mounts and on the service, so
   new URLs are signed with it;
3. remove the old one once the longest `expires_in` has passed.

### Limiting lifetime

`max_lifetime_seconds` on a mount rejects a URL that was issued for a longer
lifetime, however much time it has left:

```elixir
forward "/files", AshStorage.Plug.DiskServe,
  root: "priv/storage",
  secret: {MyApp.Secrets, :storage, []},
  max_lifetime_seconds: 600
```

It compares the token's issue time with its expiry, so clocks that differ
between the instance that signed the URL and the one that serves it do not
affect it. Keep the service's `expires_in` at or below the mount's maximum, or
every URL it signs is rejected.

## Redirects

`AshStorage.Plug.Redirect` takes the same `:inline` and 
`:content_type_fallback` options and decides the same way; see
[How the content type is chosen](#how-the-content-type-is-chosen). Because the
browser then fetches the file from the storage service, the plug passes its
decision to the service's `url/3` as an `AshStorage.Service.UrlOptions`:
`disposition: :attachment` unless the type is allowed (or the token or, on an
unsigned mount, the request asks for a download), and `disposition: :inline`
with the allowed type as `content_type` otherwise. The filename, from the
token or from `?filename=`, is passed on after cleaning.

The storage origin carries the decision only for a service that grants
`:url_disposition`:

- S3 and Azure with `presigned: true` sign it into the URL (S3's `response-content-disposition` and `response-content-type`, Azure's `rscd` and `rsct`), so it is enforced. Azure grants it when it signs the URL itself, not when it uses a configured SAS token.
- A Disk URL leads to `AshStorage.Plug.DiskServe`. When the Disk service signs URLs (has a `:secret`), the disposition, the filename and the allowed content type travel in the token, and a forced download holds there, so inline rendering needs `inline:` on both mounts.
- A Mirror grants it when its primary does.

When the plug has to force a download and the service does not grant
`:url_disposition` (S3 or Azure without `presigned: true`, Disk without a
`:secret`), it answers `403` and logs a warning: the object would be served
with the headers stored on it, and an uploaded HTML or SVG file could
render at the storage origin. Use `AshStorage.Plug.Proxy` for such a
service, or allow the types on the mount with `:inline`; an allowed type is
redirected over any service, and that origin (the bucket's host, or a CDN
domain in front of it) must then not be one your application trusts.

The plug does not ask the service whether the key exists: the storage
origin answers `404` for a missing key. A service that returns
`AshStorage.Error.NotFound` gives `404`; any other error gives `502`, and
the error is logged.

## Serve user content from a separate origin

The defaults stop a browser from running an uploaded file as a page of your 
application. They are one layer. Where you can, serve uploaded files from an 
origin that holds no session: a separate domain (for example 
`example-usercontent.com` beside `example.com`) is best, because a subdomain
is still the same site for cookies. A file that does get rendered there has nothing to steal. Mount the plug in an endpoint or router that only answers on 
that host, and point the service's `base_url` at it. The plugs do not check the 
request host.

Further headers, such as `Content-Security-Policy: sandbox`, 
`Cross-Origin-Resource-Policy` or a different `Cache-Control`, can be set by 
your own plug placed before the mount.

## One mount per policy

A mount's policy applies to every file reachable through it. Give content with 
different needs different mounts, and, for the Disk service, different roots.
