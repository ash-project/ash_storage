# Serving files

Once a file is attached, a browser needs a URL for it, and something has to
answer at that URL. This guide starts with public files on the local disk, then
adds signed URLs for private files, and then shows how to serve files through
your application.

| You want to | Read |
|---|---|
| show public files that are stored on Disk | [Public files on Disk](#public-files-on-disk) |
| give out URLs that expire, for files on Disk | [Signed URLs](#signed-urls) |
| let S3 or Azure send the files | [Files on S3 and Azure](#files-on-s3-and-azure) |
| keep the storage service out of sight, or make variants on the first request | [Serving blobs through the application](#serving-blobs-through-the-application) |

## Public files on Disk

`AshStorage.Plug.DiskServe` sends the files that `AshStorage.Service.Disk`
stores. You need two things: a `base_url` on the service, which its URLs start
with, and the plug mounted at that path.

```elixir
# in the blob resource
services do
  service :local, {AshStorage.Service.Disk, root: "priv/storage", base_url: "/files"}
end
```

```elixir
# in the router
forward "/files", AshStorage.Plug.DiskServe, root: "priv/storage"
```

The `root` is the same directory in both places. A relative one is looked up
from the directory the application was started in, so use an absolute path in a
release. In a Phoenix router, put the `forward` outside of `scope "/", MyAppWeb`,
which would add `MyAppWeb` to the name of the plug.

Now load the attachment's URL and put it in a page:

```elixir
post = Ash.load!(post, :cover_image_url)
post.cover_image_url
#=> "/files/3f9a….jpg"
```

```heex
<img src={@post.cover_image_url} />
```

Set `base_url` to a full URL, such as `"https://example.com/files"`, when the
URLs are used outside of your site, in emails for example.

These URLs are public. Anyone who has one can fetch the file for as long as it
is stored. For files that not everyone may see, use [signed URLs](#signed-urls).

### Showing files in the browser

An `<img>` tag shows an image whatever the mount says. A link is different: by
default, every file that is opened from a link is downloaded. List the content
types that the browser may show instead with `:inline`:

```elixir
forward "/files", AshStorage.Plug.DiskServe,
  root: "priv/storage",
  inline: :images
```

| `:inline` | Types the browser may show |
|---|---|
| `:none` (default) | none |
| `:images` | PNG, JPEG, GIF and WebP |
| `:documents` | the images, and PDF |
| `["image/png", "text/plain"]` | the types in the list |

> #### Leave SVG and HTML out {: .warning}
>
> SVG, HTML and XML files can run scripts, with access to the cookies and pages
> of the site that serves them. List them only for files that you wrote yourself.
> A PDF opens in the browser's viewer and cannot do that, so `:documents` has it.

### What `DiskServe` sends

| Header | Value |
|---|---|
| `Content-Type` | the type of the key's extension, such as `image/jpeg` for `.jpg`. `text/*` types have `charset=utf-8` |
| `Content-Disposition` | `inline` for a type in `:inline`, otherwise `attachment` |
| `Cache-Control` | `public`, or the mount's `:cache_control` |
| `ETag`, `Last-Modified` | from the time the file was written and its size |
| `Accept-Ranges` | `bytes` |
| `X-Content-Type-Options` | `nosniff`, on every response |

| Status | When |
|---|---|
| `200` | the file |
| `206` | the part that a `Range` header asks for, so video players can seek |
| `304` | the browser has the file already |
| `403` | the mount has a `:secret`, and the URL's token is missing or not valid |
| `404` | there is no such file |
| `405` | the method is not `GET` or `HEAD` |
| `416` | the `Range` starts after the end of the file |

New files get a key that ends in the extension of their content type, so you do
not need to tell the plug which type a file has. See
[Keys without an extension](#keys-without-an-extension) for the files that do
not.

### Caching

`Cache-Control: public` lets browsers and shared caches, such as a CDN, keep a
file, but does not say for how long. A new file always gets a new key, so the
file behind a URL never changes, and you can let caches keep it for good:

```elixir
forward "/files", AshStorage.Plug.DiskServe,
  root: "priv/storage",
  inline: :images,
  cache_control: "public, max-age=31536000, immutable"
```

A cache that kept a file goes on serving it after you purge the file.

> #### Checks in front of the mount {: .warning}
>
> If a plug in front of the mount decides who may fetch a file, set
> `cache_control: "private, no-cache"`. Otherwise a shared cache may keep the
> file and give it to anyone.

## Signed URLs

For private files, sign the URLs. A signed URL works until it expires, and
nobody can change it to reach another file. Give the service a `:url_secret`,
and the mount the same value as its `:secret`:

```elixir
# in the blob resource
services do
  service :documents,
          {AshStorage.Service.Disk,
           root: "priv/documents",
           base_url: "/documents",
           url_secret: {MyApp.Secrets, :documents, []},
           expires_in: 600}
end
```

```elixir
# in the router
forward "/documents", AshStorage.Plug.DiskServe,
  root: "priv/documents",
  secret: {MyApp.Secrets, :documents, []},
  inline: :documents
```

```elixir
defmodule MyApp.Secrets do
  def documents, do: Application.fetch_env!(:my_app, :documents_secret)
end
```

```elixir
# config/runtime.exs
config :my_app, :documents_secret, System.fetch_env!("DOCUMENTS_SECRET")
```

You load the URLs as before. They now carry a token:

```elixir
contract = Ash.load!(contract, :scan_url, actor: current_user)
contract.scan_url
#=> "/documents/3f9a….pdf?token=v1…."
```

Your policies decide who gets a URL, when it is loaded; see
[Reads](authorization.md#reads). After that the mount does not ask who is
fetching: whoever has the URL can use it until it expires. Keep `:expires_in`
short. It is in seconds, and an hour by default.

The mount sends what is in the tables above, with these differences:

- A request without a valid token gets `403`. That covers a token that has
  expired, was changed, was signed with another secret, or is for another file.
- `Cache-Control` is `private, no-cache`: only the browser keeps the file, and
  it asks again each time. `:cache_control` replaces this too.
- The token carries the blob's content type and filename. The file is sent with
  that type, and a download has the name it was attached with.

### Secrets

A `:secret` or `:url_secret` is one of:

- a string of at least 32 random bytes, for example from
  `:crypto.strong_rand_bytes(32) |> Base.url_encode64()`;
- a list of such strings, to [change the secret](#changing-a-secret);
- a `{module, function, args}` tuple, or a function without arguments, that
  returns one of these. It is called each time a URL is signed or checked.

Use a tuple in a Phoenix router, as above. The options of `forward` are
evaluated when the router is compiled, so `System.get_env/1` there reads the
variable at build time, and `fn -> … end` does not compile. A capture such as
`&MyApp.Secrets.documents/0` works as well.

> #### A secret that is `nil` turns signing off {: .warning}
>
> With `secret: nil` a mount is unsigned, and serves every file under its root to
> anyone. That is what `secret: System.get_env("DOCUMENTS_SECRET")` gives when the
> variable is not set. A tuple or a function that returns `nil` is safe: a request
> with a token raises, and one without a token gets `403`.

## Files on S3 and Azure

S3 and Azure Blob Storage send the files themselves, so you do not mount a plug.
The URLs you load point at the service.

For public files, the bucket or container has to allow public reads. Set
`:public_base_url` when a CDN or a custom domain is in front of it; the name of
the bucket or container is not added to it:

```elixir
service :images,
        {AshStorage.Service.S3,
         bucket: "my-images",
         region: "eu-west-1",
         public_base_url: "https://images.example.com",
         cache_control: "public, max-age=31536000, immutable"}
```

For private files, set `presigned: true`, and the URLs are signed and expire:

```elixir
service :documents,
        {AshStorage.Service.S3,
         bucket: "my-documents",
         region: "eu-west-1",
         presigned: true,
         expires_in: 600}
```

`AshStorage.Service.AzureBlob` takes `:public_base_url`, `:cache_control`,
`:presigned` and `:expires_in` as well. Without `:expires_in`, a signed URL is
valid for a day on S3 and for an hour on Azure.

The service sends each file with the content type and the `:cache_control` that
were stored with it. A new `:cache_control` applies to the files that you upload
from then on. No `:inline` list applies here, so the browser shows every type it
can. To make a link a download, see [Download links](#download-links).

## Two ways to serve

So far every URL has pointed at the storage service. The alternative is a URL
that points at your application, which reads the file from the service and sends
it on. Choose with
[`serve_through`](../dsls/DSL-AshStorage.md#storage-serve_through), for all
attachments of a resource or for one of them:

```elixir
storage do
  serve_through :app

  has_one_attached :avatar
  has_one_attached :export, serve_through: :service
end
```

| `serve_through` | The URL points at |
|---|---|
| `:service` (default) | the storage service, or `DiskServe` for files on Disk |
| `:app` | `AshStorage.Plug.Blobs` in your application |

The default suits most applications: S3 and Azure send the files without yours,
and `DiskServe` sends a file without reading it into memory. Serve through the
application when:

- the browser should see only your host, not the storage service's;
- you want `:inline` and the filename to work the same on every service;
- a [variant](variants.md#on-demand) should be made on the first request.

A service that makes no URLs, such as Disk without a `base_url`, is served
through the application without `serve_through :app`, once the blob resource is
set up as in the next section. Until the blob resource has a `base_url`, loading
the URL fails with `AshStorage.Error.Unsupported`.

The URLs of an attachment's variants point to the same place as the
attachment's. See [Loading variant URLs](variants.md#loading-variant-urls).

## Serving blobs through the application

`AshStorage.Plug.Blobs` serves the files of one blob resource, from any service.
Give the blob resource a `signing_secret`, which signs the URLs, and the path of
the mount as its `base_url`:

```elixir
# in the blob resource
blob do
  signing_secret {MyApp.Secrets, :blob_signing_secret, []}
  base_url "/storage/blobs"
  app_url_lifetime {10, :minute}
end
```

```elixir
# in the router
forward "/storage/blobs", AshStorage.Plug.Blobs,
  blob_resource: MyApp.Storage.Blob,
  inline: :images
```

The URLs of attachments with `serve_through :app` now lead there:

```elixir
user = Ash.load!(user, :avatar_url)
user.avatar_url
#=> "/storage/blobs/v1.…/me.png"
```

Without a `base_url` or a `signing_secret`, loading the URL fails with
`AshStorage.Error.Invalid`.

As with signed URLs, your policies apply when the URL is loaded, and whoever has
the URL can use it until it expires. That is `app_url_lifetime`, an hour by
default. To also check who is fetching, put a plug of yours in front of the
mount.

For a single URL, call `AshStorage.Operations.blob_url/2`. It takes the blob,
does not look at the attachment's `serve_through`, and can set another lifetime:

```elixir
user = Ash.load!(user, avatar: :blob)

{:ok, url} =
  AshStorage.Operations.blob_url(user.avatar.blob, serve_through: :app, expires_in: 60)
```

When the host differs between environments, set the `base_url` in the
configuration, where it wins over the one in the resource. The blob resource needs
`otp_app: :my_app` for this:

```elixir
# config/runtime.exs
config :my_app, MyApp.Storage.Blob, base_url: "https://files.example.com/storage/blobs"
```

### Mounting before `Plug.Head`

A Phoenix endpoint runs `Plug.Head` before the router, and it turns every `HEAD`
request into a `GET`. The mount above then reads the whole file from the service
to answer a `HEAD`, and the server throws the body away. If you get many `HEAD`
requests, from link previews or a CDN for example, mount the plug in the endpoint
instead, before `Plug.Head`:

```elixir
defmodule MyAppWeb.Files do
  use Plug.Router

  plug :match
  plug :dispatch

  forward "/storage/blobs",
    to: AshStorage.Plug.Blobs,
    init_opts: [blob_resource: MyApp.Storage.Blob, inline: :images]

  match _, do: conn
end
```

```elixir
# in the endpoint
plug MyAppWeb.Files
plug Plug.MethodOverride
plug Plug.Head
```

There a `HEAD` is answered from the blob's row, without asking the service.
`DiskServe` reads no file for a `HEAD` wherever you mount it.

### What `Blobs` sends

The headers come from the blob's row, not from the storage service:

| Header | Value |
|---|---|
| `Content-Type` | the blob's content type, with `charset=utf-8`. Without one, the type of the filename's extension |
| `Content-Disposition` | `inline` for a type in `:inline`, otherwise `attachment`, with the blob's filename |
| `Content-Length` | the blob's `byte_size` |
| `Cache-Control` | `private, no-cache`: only the browser keeps the file, and it asks again each time |
| `ETag` | the blob's checksum, when it has one. There is no `Last-Modified` |
| `Accept-Ranges` | `bytes`, when the service can read a part of a file, as Disk, S3 and Azure can |
| `Referrer-Policy` | `no-referrer`, because the URL is the key to the file |
| `X-Content-Type-Options` | `nosniff`, on every response |

| Status | When |
|---|---|
| `200` | the file |
| `206` | the part that a `Range` header asks for |
| `302` | the mount [redirects to the service](#redirecting-to-the-service) |
| `304` | the browser has the file already |
| `403` | the token is not valid, has expired, or is for another blob resource |
| `404` | there is no token, no such blob, or no file for it |
| `405` | the method is not `GET` or `HEAD` |
| `416` | the `Range` starts after the end of the file |
| `500` | a variant could not be generated |
| `502` | the storage service failed |
| `503` | the variant is still being generated |

A response from `403` up, other than `405`, has `Cache-Control: no-store` and a
body that names only the status. When the service fails or has no file for a
blob, the details are in your log, with the blob's id.

### Redirecting to the service

You can keep the application's URLs without sending the files through the
application. List services in `:redirect`, and the plug checks the token and then
sends the browser on to the service's URL:

```elixir
forward "/storage/blobs", AshStorage.Plug.Blobs,
  blob_resource: MyApp.Storage.Blob,
  inline: :images,
  redirect: [:documents]
```

The mount still decides whether a file is shown or downloaded, and what the
download is called. The service's URL has to carry that decision, and only a
signed URL can:

| Service | Types in `:inline` | Downloads |
|---|---|---|
| S3 or Azure with `presigned: true` | `302` | `302` |
| Disk with `:base_url` and `:url_secret` | `302` | `302` |
| S3, Azure or Disk with unsigned URLs | `302` | `502` |
| Azure with `presigned: true` and a configured SAS token | `502` | `502` |
| a service that makes no URLs | `502` | `502` |

A file that the service cannot send as asked is not sent some other way: the
answer is `502`, and the log says what the service lacks. For Disk, the
redirect leads to a `DiskServe` mount, so give that mount the same `:inline`
list. A Mirror redirects as its primary does.

A few things to know before you turn it on:

- A signed service URL lives as long as the rest of the token, or the service's
  `:expires_in` when that is shorter. When the token has less than a minute left
  it lives a minute, so a file can be fetched for a short time after the token
  expired.
- An unsigned service URL does not expire. Whoever is redirected to it can go on
  using it for as long as the file is stored.
- A script that fetches the file, rather than a link or an `<img>`, follows the
  redirect to the service. The service must then allow your site with CORS.

### Variants through the application

A URL can also name a [variant](variants.md) of a file. The first request
generates the variant, stores it and sends it; later requests get the stored
file. This is how variants with `generate: :on_demand` are made, and it also
fills in `:eager` and `:oban` variants that are not ready yet.

```elixir
storage do
  has_one_attached :avatar do
    serve_through :app
    variant :thumbnail, MyApp.Thumbnail, generate: :on_demand
  end
end
```

```elixir
user = Ash.load!(user, :avatar_thumbnail_url)
```

The first request runs the transformation while the client waits, so use
`generate: :eager` or `generate: :oban` for one that takes long.

A second request for the same variant waits for the first, for up to 15 seconds.
Set `:variant_wait_seconds` on the mount to change that. After it the answer is
`503`, with a `Retry-After` of 5 seconds.

The answer is `404` when:

- the variant does not accept the file's content type, or its transform does not
  apply to the file;
- the variant, the attachment or the resource is not declared any more;
- generating it failed before. A request tries again once the blob resource's
  `variant_timeout`, 15 minutes by default, has passed since the failure. The
  request that ran into the failure got `500`, or `404` when the original file
  was missing.

## Download links

Sometimes a link should download a file even though its type is in `:inline`. On
an unsigned `DiskServe` mount, add `disposition=attachment` to the query of the
URL. The browser names the download after the key, unless you add a `filename`:

```elixir
query = URI.encode_query(disposition: "attachment", filename: "holiday.jpg")

post.cover_image_url
|> URI.new!()
|> URI.append_query(query)
|> URI.to_string()
```

For any other URL, ask for one that forces the download. It has the blob's
filename:

```elixir
post = Ash.load!(post, cover_image: :blob)
{:ok, url} = AshStorage.Operations.blob_url(post.cover_image.blob, disposition: :attachment)
```

Pass `serve_through: :app` as well for a URL of `AshStorage.Plug.Blobs`. A service
URL has to be signed for this, as in
[Redirecting to the service](#redirecting-to-the-service). Otherwise the result is
`AshStorage.Error.Unsupported`.

Neither way works in the other direction: no URL can make the browser show a type
that is not in the mount's `:inline`.

## Edge cases

The rest of this guide is for when something above does not fit. Most
applications do not need it.

### Keys without an extension

A key has no extension when its file was attached as `application/octet-stream`,
without a content type or with one that the `MIME` library does not know, or when
it was stored before keys had extensions; see
[Extensions](storage-keys.md#extensions). On an unsigned `DiskServe` mount, the
type of such a file then comes from the `filename` in the query, which the Disk
service adds to its URLs for these files:

    /files/3f9a…?filename=notes.txt

If that gives no type either, the file is sent as `application/octet-stream`, or
as the mount's `:content_type_fallback`.

Anyone can change the `filename` in the query, and so choose the type of these
files. That is harmless with the built-in `:inline` sets. If you list a type that
runs scripts, such as `text/html`, sign the URLs. A signed mount ignores
`filename` and `disposition` in the query. It takes the type from the token, and
goes by the key only when the token has none.

### Conditional and range requests

Both plugs answer `If-None-Match`, and a `Range` with one range on a `GET`. Some
requests get the whole file with `200` instead of a part: a `Range` with several
ranges or in another unit than bytes, any range of an empty file, and an
`If-Range` that is a date or another `ETag`. `DiskServe` also answers
`If-Modified-Since`, when there is no `If-None-Match`. Neither plug looks at
`If-Match` or `If-Unmodified-Since`.

`DiskServe` makes the `ETag` from the time and the size of the file. When you
copy the files to another disk, keep their times, with `cp -p` or `rsync -t`.
Otherwise browsers and caches fetch every file once more.

### Changing a secret

To change a secret without breaking the URLs that are in use:

1. Add the new secret after the old one, `[old, new]`, on every mount, so that
   both are accepted.
2. Put the new one first, `[new, old]`, on the mounts and the service, so that
   new URLs are signed with it.
3. Remove the old one once the last URL it signed has expired.

A blob resource's `signing_secret` takes a list in the same way. It also signs
[blob ids](direct-uploads.md#signed-blob-ids), so keep the old one for at least
the blob resource's `grace_period`.

### Limiting lifetime

`:max_lifetime_seconds` on a mount refuses URLs that were made to last longer
than you allow, however much time they have left:

```elixir
forward "/documents", AshStorage.Plug.DiskServe,
  root: "priv/documents",
  secret: {MyApp.Secrets, :documents, []},
  max_lifetime_seconds: 600
```

They get `403`. Keep the service's `:expires_in` at or below the limit, or the
mount refuses every URL the service makes. `AshStorage.Plug.Blobs` takes the
option too, and raises when it is less than the blob resource's
`app_url_lifetime`.

### Serve user content from a separate origin

A file's content type is what its uploader said it is. `nosniff` keeps the browser
from guessing another, and `:inline` keeps it from running a file as a page of your
site. For a second layer of protection, serve uploaded files from a host that has
no session, so that a file that does run has nothing to steal. A separate domain,
such as `example-usercontent.com` beside `example.com`, is best: for cookies, a
subdomain is still the same site.

Mount the plug in an endpoint or a router that answers only on that host, and use
the host in the `base_url`. The plugs do not check the host of a request.

The same goes for S3 and Azure: do not put a custom domain in front of a bucket
of user content if your application trusts that domain.

To send more headers, such as `Content-Security-Policy: sandbox`, set them in a
plug in front of the mount. A header from the tables above cannot be changed that
way. The plugs send no CORS headers and answer `OPTIONS` with `405`, so when
scripts of another site fetch the files, put a CORS plug in front too.

### One mount per policy

The options of a mount apply to every file it can reach. When some files need
other options, give them another mount and, on Disk, another service with another
`root`. Give each signed mount a different secret as well: a token is valid on
every mount with the same secret.

### What a URL reveals

A token is signed, but not encrypted. Whoever has the URL can read what is in it:
the key, the filename and the content type for a signed Disk URL, and the blob's
primary key, its tenant and the name of the blob resource for a URL of
`AshStorage.Plug.Blobs`. URLs also end up in logs and in the browser's history,
and work there until they expire.

### Files without a blob

`DiskServe` looks at the disk, not at your database, so it also serves a file
under the `root` that was not attached. On a signed mount you have to make the URL
yourself:

```elixir
context =
  AshStorage.Service.Context.new(
    base_url: "/documents",
    url_secret: {MyApp.Secrets, :documents, []}
  )

{:ok, url} =
  AshStorage.Service.Disk.url("reports/2024.pdf", context, %AshStorage.Service.UrlOptions{})
```

Both kinds of mount answer `404` for a path that could lead outside of the
`root`. See [Keys in requests](storage-keys.md#keys-in-requests).

### Many downloads from S3 and Azure at once

A file that `AshStorage.Plug.Blobs` sends from S3 or Azure takes one connection of
the service's read pool until the client has the whole file. The pool has 50
connections by default. When all are in use, a read waits for 5 seconds and then
fails, and the plug answers `502`. Analyzers and variants read from the same pool.

If slow clients use up the pool, raise the service's `:read_pool_size`, or
[redirect to the service](#redirecting-to-the-service), which takes no
connection. A client that takes no data for 60 seconds loses the connection, and
that download fails.

### Downloads that break off

`AshStorage.Plug.Blobs` sends a file while it reads it. If the service fails in
the middle, the status has already been sent, so the response ends early instead:
the client gets fewer bytes than `Content-Length` said, and can tell that the file
is not complete.

The plug goes by the `byte_size` in the blob's row. When the stored file has
another size, the plug writes the blob's id to the log. A file that is shorter
breaks off as above, one that is longer is cut at `byte_size`, and one that is
empty gets `502`.

### Options that are wrong

Both plugs raise an `ArgumentError` for an option they do not know, so a typo
such as `secrets:` does not leave a mount unsigned. `AshStorage.Plug.Blobs` also
raises for a blob resource without a `signing_secret`, and for a name in
`:redirect` that the blob resource does not declare. A Phoenix router checks the
options on each request, so you see the error on the first request, not when you
compile.
