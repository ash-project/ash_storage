# Variants

Variants transform uploaded files into new files — image thumbnails, format conversions, PDF previews, video thumbnails, etc. Each variant produces a new blob record linked back to the source blob.

## Defining a variant

Implement the `AshStorage.Variant` behaviour:

```elixir
defmodule MyApp.Thumbnail do
  @behaviour AshStorage.Variant

  @impl true
  def accept?(content_type), do: String.starts_with?(content_type, "image/")

  @impl true
  def transform(source_path, dest_path, opts, _source) do
    width = Keyword.get(opts, :width, 200)
    height = Keyword.get(opts, :height, 200)
    # Use any image library — this example uses the `image` package
    source_path
    |> Image.open!()
    |> Image.thumbnail!("#{width}x#{height}", crop: :center)
    |> Image.write!(dest_path)
    {:ok, %{content_type: "image/webp"}}
  end
end
```

- `accept?/1` receives the source blob's content type. Return `false` to skip this variant for incompatible files.
- `transform/4` receives the source file path, the destination path to write to, any opts from the DSL, and what is known of the source. Return `{:ok, metadata}` or `{:error, reason}`.

The fourth argument is a map of the source blob's `:filename`, `:content_type`, `:byte_size`, `:metadata` and `:analysis`. `:analysis` holds the results of the analyzers that have run by the time the variant is generated: an eager variant sees the eager analyzers' results, and no `analyze: :oban` analyzer's; an `:oban` variant, or one generated on demand, sees an `analyze: :oban` analyzer's only if its job has finished. See `c:AshStorage.Variant.transform/4`.

```elixir
@impl true
def transform(source_path, dest_path, opts, source) do
  quality = if source.byte_size > 5_000_000, do: 60, else: 80
  # ...
  {:ok, %{content_type: "image/webp", filename: Path.rootname(source.filename) <> ".webp"}}
end
```

The metadata map a transform returns can include:

- `:content_type` — the media type of the output, `type/subtype`. It is stored as it is compared: trimmed, lower-cased and without parameters, so `"Image/WebP; q=1"` is `"image/webp"`. Defaults to the source blob's content type. The variant's key ends in the extension of this type, so return it when the output has another type than the source.
- `:filename` — the variant blob's filename, a non-empty string without `/`, `\` or control characters. Defaults to `"variant_name_original_filename"`.
- Any other keys are stored in the variant blob's `analysis`, under `"transform"`, with string keys.

A `:content_type` or `:filename` that breaks these rules fails the generation, as `{:error, reason}` does, and the variant's row is `:failed` with the reason. `nil` counts as not returned, so the default applies.

## Adding variants to attachments

Declare variants inside `has_one_attached` or `has_many_attached` blocks
(see [`variant`](../dsls/DSL-AshStorage.md#storage-has_one_attached-variant) in the DSL reference):

```elixir
storage do
  has_one_attached :cover_image do
    variant :thumbnail, {MyApp.Thumbnail, width: 200, height: 200}, generate: :eager
    variant :hero, {MyApp.Thumbnail, width: 1200, height: 630, format: :jpg}, generate: :eager
  end
end
```

This automatically adds URL calculations to the resource:

- `:cover_image_thumbnail_url`
- `:cover_image_hero_url`

For `has_many_attached`, the calculations return arrays:

- `:photos_thumbnail_urls`

## Generation modes

Each variant has a `generate` option controlling when the transformation runs:

### Eager (default)

```elixir
variant :thumbnail, MyApp.Thumbnail
```

The variant is generated synchronously during the attach operation. The source file data is downloaded from storage, transformed, and the result is uploaded — all before the attach response is returned.

Eager variants are generated before the action's transaction, after the eager analyzers, so their rows and files exist before the record is written. A variant that fails fails the attach, with `AshStorage.Error.VariantUnavailable` inside `Ash.Error.Invalid` for a transform that fails: a file the attach uploaded is removed again with the variants made so far, and a blob from a direct upload keeps them and the failed variant's row, to be attached again; that attach tries the failed variant again. A variant another call is generating at the same moment is left to that call, and the attach goes on without it. A blob the record already has under the attachment is not generated for again. Inside a transaction you opened, the attach locks the record's row first, the variants are generated in the transaction, and the source blob's row stays locked until it ends. What can still deadlock (Postgres reports `40P01`) is `ensure_variant/4` in your transaction, followed in that transaction by a write to a record that another call is attaching the same blob to. Lock the record's row, or write it, before the call, or make the call outside the transaction; the error can also be retried.

### Oban (background)

```elixir
variant :thumbnail, MyApp.Thumbnail, generate: :oban
```

The variant is queued for background generation via AshOban. See [Oban setup](#oban-setup) below.

### On demand

```elixir
has_one_attached :cover_image do
  serve_through :app
  variant :thumbnail, MyApp.Thumbnail, generate: :on_demand
end
```

The variant is generated by the first request to its URL, which `AshStorage.Plug.Blobs` answers. So the attachment's URLs have to go through the application: declare `serve_through :app` on the attachment or in the `storage` section, and mount the plug (see [Serving blobs through the application](serving.md#serving-blobs-through-the-application)). A variant generated on demand on an attachment that does not declare it does not compile, and the error says what to declare instead.

The first request for each variant runs the transformation in the request's process, and the client waits for it. A request that comes while another call generates the variant waits for that call, for up to the mount's `:variant_wait_seconds`, and then gets `503`. A variant whose generation failed gets `404` until the blob resource's `variant_timeout` has passed since the failure; the next request after that tries again. See [Variants through the application](serving.md#variants-through-the-application). A transformation that takes long belongs in `generate: :eager` or `generate: :oban`.

An attachment whose files are public, with URLs that lead to the service, to a CDN or to an unsigned `AshStorage.Plug.DiskServe` mount, uses `:eager` or `:oban`: nothing there can generate a variant on a request.

## Loading variant URLs

```elixir
post = Ash.load!(post, [:cover_image_thumbnail_url, :cover_image_hero_url])
post.cover_image_thumbnail_url
#=> "http://localhost:4000/storage/a81bf21e..."
```

Loading a variant's URL never generates the variant and writes nothing. Where the URL points is decided as for the attachment's URL (see [Two ways to serve](serving.md#two-ways-to-serve)):

- **Through the application**: the URL of the variant at `AshStorage.Plug.Blobs`, whatever the variant's `generate` mode, made without reading the variant's row. The first request to it generates the variant if no call has. It is `nil` when no file is attached, or when the variant does not accept the file's content type, and it is valid for the blob resource's `app_url_lifetime`.
- **At the service**: the service's URL of the variant's file once the variant is ready, for its current definition (see [Cache invalidation via digest](#cache-invalidation-via-digest)), and `nil` until then: before a `generate: :oban` variant's job has run, while another call generates it, after it failed, and when the variant does not accept the file. The ready variants of all the records loaded are read at once.

An attachment that declares `serve_through :service`, or nothing, on a service that makes no URLs goes through the application when the blob resource has a `base_url`, and so do its variants' URLs, whatever their mode.

## Generating a variant now

`AshStorage.Operations.ensure_variant/4` generates a variant of a record's
files when you call it, and returns once it exists:

```elixir
{:ok, thumbnail} = AshStorage.Operations.ensure_variant(post, :cover_image, :thumbnail)
{:ok, thumbnails} = AshStorage.Operations.ensure_variant(post, :photos, :thumbnail)
```

For a `has_one_attached` it returns the variant's blob, or `nil` when no
file is attached or the variant does not accept it; for a
`has_many_attached`, the variants of the files the variant accepts, in the
order the attachment loads them. A variant that is ready is returned as it
is, whatever its `generate` mode, so the call also suits a task that fills
in variants after a new one is declared, or a test that needs one.

It generates as an attach does: a variant that failed before is tried
again at once. A variant another call is generating is waited for: the
call reads its row again every 250 ms, without holding a lock or a
transaction open, for up to `:wait_seconds` (15 by default) for each file,
and then returns `AshStorage.Error.VariantUnavailable` with the reason
`:in_progress`. The first failure stops the call and is returned: a
transform that returns an error, an exception included, or returns what
the library refuses, is `VariantUnavailable` with the reason
`:transform_failed` and the text in `:detail`, as the variant's row keeps
it: the message of an exception, a string as it is, the `inspect` of any
other term, cut to 500 characters. A transform that raises raises to the
caller.

What a transform returns as its error is kept on the variant's row and
shown in that error, in the record of a `:generate_variant` job and in
logs. A transform should not return the file's contents or a secret in
it.

The attachment and its blobs are read as the caller, with `:actor`,
`:tenant`, `:authorize?` or `:scope`, so a caller who may not read the
attachment gets an error or no file. The variant's row is written as the
library's calls write, with no policy of yours needed for it.

## How variant blobs are stored

Variant blobs are stored in the same blob resource as source blobs, with four additional fields:

- `variant_of_blob_id` — references the source blob
- `variant_name` — e.g. `"thumbnail"`
- `variant_digest` — the variant's digest (below)
- `variant_status` — `:ready` once the variant's file is stored; see below

The blob resource has a self-referential `:variants` relationship, which holds the ready variants, so you can load them:

```elixir
post = Ash.load!(post, cover_image: [blob: :variants])
post.cover_image.blob.variants
#=> [%MyApp.StorageBlob{variant_name: "thumbnail", ...}]
```

## How a variant is generated

A variant's row is the claim of the call that generates it, so that two calls never generate one variant at once (on ETS they can; see [Data layers without foreign keys or unique indexes](database.md#data-layers-without-foreign-keys-or-unique-indexes)):

1. Under the lock on the source blob's row, the call inserts the variant's row as `:processing`, with a token and the key it will write to, or takes over an existing row that is open to it (below). The lock on the source comes first: the insert takes a share lock on the source through the foreign key, and two transactions that inserted and then locked the source would deadlock.
2. The download, the transformation and the upload run with no lock held. The key ends in the extension of the source's type; when the transformation returns a type with another extension, the call writes the key again with that one before it uploads.
3. Under the lock on the variant's row, the call writes what the transformation made and `:ready`, if the row still carries its token. A call whose claim was taken over, or whose row was purged meanwhile, deletes its upload and gives no variant.

A row is open to a call when it is `:pending`, or `:processing` for longer than the blob resource's `variant_timeout`, which defaults to 15 minutes and should be longer than the slowest transformation:

```elixir
blob do
  variant_timeout {30, :minute}
end
```

A takeover writes to a new key. Once it is committed, the earlier claimant's file, if that call wrote one, is deleted. A takeover inside a transaction you opened leaves that file in the service, since the transaction may still roll back to the earlier claim; no row names the file afterwards, and no purge finds it. A variant that fails is `:failed`, with the reason in the row, whether the transformation, the upload or the write of the finished row failed; in the last two cases the upload is deleted. An exception, an exit or a throw marks the row in the same way. A call whose process dies, such as that of a request whose client left, has its claim released by a process that watched it: the row goes back to `:pending` and the file under the claim's key is deleted, unless another call has taken the row over; on a background job's last attempt the row becomes `:failed` instead, as it does when that attempt fails. Otherwise the next call generates the variant at once, and on a blob resource with the `:generate_variant` trigger the scheduler finds the row and its job generates it, whatever the variant's mode. A call inside a transaction you opened has no such watcher, since the claim rolls back with it. Only a release that fails, which is logged, a node that stops, or a row that cannot be written at all leave the row `:processing` until `variant_timeout` has passed. An attach of the blob through an attachment that declares the variant tries it again at once, and so does `ensure_variant/4`; a request to its URL through the application does once `variant_timeout` has passed since the failure. Attaching a blob that the record already holds under the attachment starts nothing, and does not try a failed variant again. Only `:ready` rows are in `variants` and give URLs.

The claims and their ends are written in separate transactions, or in yours when you run the attach or `ensure_variant/4` in one. In a transaction of yours, an action's or one opened with `Ash.transact/3`, Ash holds their notifications until that transaction commits, and drops them if it rolls back. Inside `Repo.transaction/1`, or another transaction not opened through Ash such as `Ash.DataLayer.transaction/2`, the notification is not sent, and Ash logs "Missed 1 notifications".

## Purging

Variants go with their source. Purging an attachment, replacing a `has_one_attached`
file, a `dependent: :purge` destroy and the `:purge_blob` action all remove the source
blob's variant rows before its own row, and delete the variants' files with the source's.

## Cache invalidation via digest

Each variant definition has a digest, `"v1:"` and 16 hex digits, computed
from its name, its options and its `version`. Change the options (resize
from 200x200 to 300x300) and the digest changes, so the old row no longer
counts: a URL through the application leads to the new variant, which the
first request to it generates, and a URL from the service is `nil` until
the new variant exists. An attach of the file, or `ensure_variant/4`,
generates it for a `generate: :eager` or `generate: :oban` variant.

The module is not part of the digest. When a module changes what it makes
from the same options, give the variant a `version`, an integer or a string,
and change it with the module:

```elixir
variant :thumbnail, {MyApp.Thumbnail, width: 200}, version: 2
```

For the same reason, two attachments that hold the same blob and declare a
variant with the same name, options and `version` share one variant row,
whatever their modules. Give variants that differ different names or
versions.

The digest encodes the options as data, the same way on every OTP release:
their top-level keys in sorted order, nested lists in the order given, maps
sorted by key. Options and `version` may hold atoms, strings, numbers, and
tuples, lists and maps of them; a variant with a function, pid, reference,
port or struct in them does not compile.

The rows of an older digest stay until you remove them: nothing removes them on
its own, since during a deploy both definitions are in use. Once the deploy has
finished, `mix ash_storage.variants.prune` removes them with their files; see
[Variants of an older definition](purging-and-cleanup.md#variants-of-an-older-definition).

## Oban setup

To use `generate: :oban`, add AshOban to your blob resource with a trigger named `:generate_variant`. Its `where` is required: without it the scheduler would enqueue a job for every blob. Its `read_action :read_blobs` is optional, and keeps the trigger working whatever primary read the resource declares later; see [Analyzers](analyzers.md#background-analysis-with-ashoban):

```elixir
defmodule MyApp.StorageBlob do
  use Ash.Resource,
    extensions: [AshStorage.BlobResource, AshOban]

  blob do
  end

  oban do
    triggers do
      trigger :generate_variant do
        action :generate_variant
        read_action :read_blobs

        where expr(variant_due)

        scheduler_cron("* * * * *")
        max_attempts(3)
        scheduler_module_name(MyApp.StorageBlob.GenerateVariantScheduler)
        worker_module_name(MyApp.StorageBlob.GenerateVariantWorker)
      end
    end
  end

  attributes do
    uuid_primary_key :id
  end
end
```

An attach writes a `:pending` row for each `generate: :oban` variant that accepts the file and has none, and enqueues one job per row, in the transaction that writes the attachment row; a job that runs before that transaction commits finds nothing. A `:failed` row is put back to `:pending` and enqueued again. Each job runs one variant, with the module and options its declaration has when the job runs, found through the attachment rows that hold the source blob. One variant's failure touches no other. A failed attempt puts the row back to `:pending`, and AshOban tries the job again; after the trigger's last attempt the row stays `:failed`, and the scheduler does not take it up again: the next attach of the blob through an attachment that declares the variant does, or a request to its URL through the application once `variant_timeout` has passed. The trigger's `max_attempts` sets the number of attempts; without it AshOban makes one, so a variant's first failure is its last. A row whose variant no attachment holding the source declares any more becomes `:failed`; one whose definition no longer accepts the source becomes `:not_applicable`.

The scheduler's `where`, `variant_due`, holds the rows that are `:pending`, and those `:processing` for longer than `variant_timeout`, whose claimant presumably stopped without releasing them.

A job carries the actor of the call that enqueued it only when the trigger, or
the `:ash_oban` application config, has an actor persister. Otherwise it runs
with no actor, or with the trigger's `default_actor` (AshOban 0.8.11 or later).
With policies on the blob resource, see
[Authorization and multitenancy](authorization.md) for the bypasses the jobs
need.

If you use `generate: :oban` without this trigger configured, the host resource does not compile, and the error shows the trigger to add; give it `max_attempts` as above.

## Mixing generation modes

You can combine modes on the same attachment:

```elixir
has_one_attached :photo do
  serve_through :app

  variant :thumbnail, {MyApp.Thumbnail, width: 100}, generate: :eager
  variant :hero, {MyApp.Thumbnail, width: 1200}, generate: :oban
  variant :square, {MyApp.Thumbnail, width: 500, crop: :center}, generate: :on_demand
end
```

Eager variants exist once the attach returns. Oban variants are generated in the background. On-demand variants are generated by the first request to their URL. Through the application every variant's URL leads to the variant route, so a request for an `:oban` variant whose job has not run yet generates it, and the job then finds nothing to do.

On an attachment whose URLs point at the service, declare only `:eager` and `:oban` variants; an `:oban` variant's URL is `nil` until its job has run.
