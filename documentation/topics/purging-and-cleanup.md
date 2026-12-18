# Purging and cleanup

A blob is a row in the blob resource and a file in a storage service. This
guide covers how both go away: when a blob is purged, who purges it, what is
left when something fails, and what an application schedules so that nothing
stays behind for good.

## The states of a blob

| `state` | |
|---|---|
| `pending` | created by `AshStorage.Operations.prepare_direct_upload/3`, or by an attach just before it uploads; the file may not be in the service yet |
| `stored` | the file is in the service |
| `purging` | marked for purge; the `:purge_blob` action removes the blob's variants, the blob, and their files |

Only the blob resource's `:purge_blob` action destroys blob rows and deletes
files. It refuses a blob that a row of any attachment resource still
references, and puts such a blob back to `:stored` if it was `:purging`.

## Who purges when

A blob that loses its last attachment row through `purge_<name>`, a
replacement on a `has_one_attached`, or a `dependent: :purge` host destroy is
marked `:purging` in that action. What happens next depends on whether the
blob resource has an AshOban trigger named `:purge_blob`, and on whether the
action ran inside a transaction the caller opened:

| | trigger named `:purge_blob` | no such trigger |
|---|---|---|
| the action's transaction | the trigger's job is enqueued in that transaction | `:purge_blob` runs once the transaction has ended; a failure is logged and the blob stays `:purging` |
| inside a transaction the caller opened | the job is enqueued in the caller's transaction | nothing is purged; the blob stays `:purging` |
| what retries or picks up the rest | the trigger's scheduler, whose `where` is `state == :purging` | `AshStorage.Operations.purge_marked/2`, which `AshStorage.Operations.sweep/2` also calls first |

A file that cannot be deleted keeps its blob `:purging`, with its row, and
the next purge tries again. On data layers without transactions (ETS) each
file is deleted before its row for the same reason.

`detach_<name>` and `dependent: :detach` remove the attachment row only. The
blob and its file are kept, and the detach stamps the blob's `updated_at`.
Such a blob is purged by the sweep once its grace period has passed, if no
attachment row references it again by then.

## `purge_marked/2`

`AshStorage.Operations.purge_marked/2` purges the `:purging` blobs of a blob
resource, up to `:limit` (1,000 by default) per call, in the caller's tenant:

```elixir
{:ok, %{purged: purged, restored: restored, errors: errors}} =
  AshStorage.Operations.purge_marked(MyApp.Storage.Blob)
```

`restored` counts blobs it found marked while an attachment row references
them; they are put back to `:stored`. It also counts variants that an
attach put back after the call read them. Each entry of `errors` is a
`{blob_id, reason}` for a blob that stays `:purging`, and is also logged.
`reason` is the error of the `:purge_blob` action, described below.
Call it on a schedule when there is no `:purge_blob` trigger: it purges what
a failed purge left `:purging` and what was marked inside a transaction you
opened. `sweep/2` calls it first.

The `:purge_blob` action refuses a blob with one of these errors, inside
`Ash.Error.Invalid`, and leaves its row and its file as they are:

| Error | When |
|---|---|
| `AshStorage.Error.PurgeRefused`, reason `:in_use` | an attachment row references the blob |
| `AshStorage.Error.PurgeRefused`, reason `:file_not_deleted` | the service did not delete a file; its error is logged with the key |
| `Ash.Error.Changes.StaleRecord` | the blob is not `:purging` under the lock, and the action runs as the `:purge_blob` trigger's job, or was given the blob as `:purging` |
| `Ash.Error.Query.NotFound` | the blob's row is gone |

A blob put back to `:stored` before its `:purge_blob` job reads it no
longer matches the trigger's `where`, and AshOban cancels the job without
running the action. One put back after that read is refused by the action
with `StaleRecord`, and AshOban cancels the job as well. Either way the
blob and its file stay. Called any other way than as that job, the action
purges a `:stored` blob it is given.

## The sweep

Some blobs are never marked, because they never lose an attachment row: they
never had one, or a detach removed it.

- a direct upload that was prepared and never attached;
- the blob of a direct upload whose attach failed after the upload was
  confirmed: the blob stays `:stored`, so that the client can attach it
  again;
- the blob of a direct upload that did not match what was declared: the
  attach that compares it deletes the upload and leaves the blob
  `:pending`, so that the client can send the right file to the same
  target, and the sweep deletes the blob and whatever lies under its key;
- a blob whose attach died between creating its row and linking it, such as
  when the node stopped;
- a detached blob.

`AshStorage.Operations.sweep/2` collects them. A blob qualifies when it is a
source blob (variants go with their source), is not `:purging`, no row of any
attachment resource of the blob resource references it, and its `updated_at`
is older than the blob resource's grace period.

```elixir
{:ok, counts} = AshStorage.Operations.sweep(MyApp.Storage.Blob)
```

A call runs two passes, each up to `:limit` blobs (1,000 by default):

1. it purges the blobs already `:purging`, as `purge_marked/2` does;
2. it reads the qualifying blobs, oldest first, and runs the blob resource's
   `:sweep_blob` action on each. The action locks the blob's row, checks it
   again, and marks it `:purging`; a blob that no longer qualifies, because it
   was attached in the meantime, is left as it is. With a `:purge_blob`
   trigger the marked blobs are left to its jobs; without one this call
   purges them.

The result counts both passes:

| key | |
|---|---|
| `purging` | blobs found `:purging` |
| `unattached` | blobs found that qualify |
| `marked` | blobs this call marked |
| `purged` | blobs this call removed |
| `restored` | `:purging` blobs that an attachment row references, put back to `:stored`, and variants that an attach put back after the call read them |
| `errors` | `{blob_id, reason}` for each blob that could not be marked or purged |

`dry_run?: true` counts `purging` and `unattached` and changes nothing.

One call sweeps one tenant, the one in its options; with context
multitenancy, call it once per tenant. A blob resource whose multitenancy
differs from one of its attachment resources' is refused with
`AshStorage.Error.Invalid`, reason `{:tenancy_mismatch, detail}`, since a
tenant's sweep could not see every row that references a blob.

On Postgres the sweep finds the qualifying blobs in one query, through the
blob resource's private calculation `sweepable`. On ETS and Mnesia it reads
the blobs by state and age and looks each one up in the attachment resources.

## The grace period

The option is [`grace_period`](../dsls/DSL-AshStorage.BlobResource.md#blob-grace_period) in the DSL reference.

```elixir
blob do
  grace_period {48, :hour}
end
```

The grace period is counted from the blob's `updated_at`, and the
`:sweep_blob` action enforces it whatever selected the blob. It has to outlast
the upload targets and signed URLs the library hands out, and the attach
that follows an upload:

| | valid for |
|---|---|
| S3, Azure Blob Storage and Disk direct upload | 900 seconds by default, `:upload_expires_in` of `prepare_direct_upload/3` |
| Signed blob id | a day by default, never longer than the grace period |

A signed blob id cannot be issued for longer than the grace period: a
lifetime over it is refused. When the grace period is lowered, an id signed
under the longer one is refused if its lifetime, from when it was signed to
when it expires, is over the new grace period; an id with a shorter lifetime
stays valid. Lowered below the lifetime of upload targets already issued,
the grace period lets the sweep remove a row whose target still takes an
upload. Signing an id for a blob that no
attachment row references and whose grace period would end first stamps the
blob's `updated_at`.

A blob is counted from when it was prepared, and a detached blob from its
detach. Raise the grace period when clients may attach a blob later than two
days after its upload or its detach, or when you detach a blob to attach it
again later.

## Running the cleanup

Without AshOban, call `AshStorage.Operations.sweep/2` from whatever runs your
scheduled work, for example once an hour. It also purges what was left
`:purging`, so it replaces a separate call of `purge_marked/2`.

With AshOban, two triggers on the blob resource do the same in jobs:

```elixir
oban do
  triggers do
    trigger :purge_blob do
      action :purge_blob
      read_action :read_blobs
      where expr(state == :purging)
      scheduler_cron "* * * * *"
      max_attempts 3
    end

    trigger :sweep_blob do
      action :sweep_blob
      read_action :read_blobs
      where expr(sweepable)
      scheduler_cron "0 * * * *"
    end
  end
end
```

The `:sweep_blob` job marks one blob, and the `:purge_blob` job purges it.
Both triggers must run the action of their name and have a `where`;
otherwise the blob resource does not compile. Tenants come from AshOban's
`list_tenants`.

From a shell, `mix ash_storage.sweep` runs one sweep:

```console
$ mix ash_storage.sweep MyApp.Storage.Blob --dry-run
$ mix ash_storage.sweep MyApp.Storage.Blob --limit 500 --tenant acme
```

It prints the counts and one line per error, and exits with a non-zero
status when there was an error.

## Variants of an older definition

A variant row stays when its declaration changes: its options or its
`version` (which change its digest), its name, or the attachment or host
that holds its source. The sweep never removes it, since its source is
still attached, and nothing else does on its own: while a deploy rolls out,
the old and the new definition are both running, and each one's variants
are stale to the other.

`AshStorage.Operations.prune_variants/2` removes them once the deploy has
finished. A variant is stale when its name and digest are not among the
variants that the attachments holding its source declare now.

```elixir
{:ok, %{stale: stale, purged: purged, restored: restored, errors: errors}} =
  AshStorage.Operations.prune_variants(MyApp.Storage.Blob)
```

- Only a source that an attachment row references is judged. The variants
  of a source with none go with it when the sweep removes it.
- A row of an attachment, or of a host, that is no longer declared counts
  for nothing: its source's variants are all stale.
- Rows of every status are taken, except one being generated whose
  `variant_timeout` has not passed, and one that an attachment row
  references, which is not counted either.
- Each stale variant is checked again and marked `:purging` under the lock
  on its source's row, which an attach takes when it links, so a variant
  that became current before the mark is kept. With a `:purge_blob`
  trigger its job is enqueued; without one the call purges it, the file
  before the row. One that could not be purged stays `:purging` and is
  taken again by the next call, or by `purge_marked/2` and the sweep.
- An attach that links the source after the mark makes the attachment's
  variants current again. Under the same lock it puts the rows of its eager
  and `:oban` variants back from `:purging`, and their purge leaves them:
  the call counts them in `restored`, and AshOban cancels their
  `:purge_blob` jobs, whether a job reads the row before the attach or
  after it. An eager variant that the attach generated before its
  transaction and whose row the purge has already removed fails the
  attach with `Ash.Error.Changes.StaleRecord`; attaching the file again
  makes it.
  An `:oban` variant's missing row is written again by the attach, as
  always.
- A host that an attachment resource lists but that cannot be loaded, or
  that does not use that attachment resource, fails the call with
  `AshStorage.Error.Invalid`, reason `{:host_not_loaded, detail}` or
  `{:not_a_storage_host, detail}`, whose detail names it, before anything
  is changed: it would otherwise look like a
  host that declares nothing, and its variants would all be stale.
- `:limit` (1,000 by default) bounds the stale variants taken. The call
  reads the variant rows by key, in pages of `:limit` rows and at least
  100, until it has found that many or the rows end; for each source it
  meets, one read for whether a row references it and one per attachment
  declaration, and one per stale variant for whether a row references it.
  Variants whose file cannot be deleted stay `:purging` and count towards
  `:limit` on every call until they are purged. Run it as a task, not in a
  request.
- `dry_run?: true` counts the stale variants and changes nothing.
- One call prunes one tenant, as the sweep does.

From a shell, after the deploy:

```console
$ mix ash_storage.variants.prune MyApp.Storage.Blob --dry-run
$ mix ash_storage.variants.prune MyApp.Storage.Blob --limit 500 --tenant acme
```

It prints the counts and one line per error, and exits with a non-zero
status when there was an error.

## The service a purge uses

Every purge, the trigger's job, `purge_marked/2`, the sweep and the purge a
host's action runs itself, deletes a file through the service its blob's row
names, as that name is defined when the purge runs. A row whose name the blob
resource no longer declares cannot be purged: the blob stays `:purging` and
is listed in `errors`, with `AshStorage.Error.UnknownService`, until the name
is declared again. See "A blob's row names its service" in
[Migrating to 1.0](migrating-to-1.0.md).

A custom service: `delete/2` must return `:ok` for a key that holds no
file, as the bundled services do: the library deletes the key of an upload
that failed part way, and purges variant rows that were never generated.

## A rollback inside your own transaction

An attach, purge or detach that runs inside a transaction you opened does its
work in that transaction, and a rollback undoes the rows but not the service:

- A file an attach uploaded stays in the service without a row. If the attach
  fails in its own hooks it deletes the file before it returns the error;
  if your code rolls the transaction back afterwards, nothing finds the file.
- A purge deletes nothing before your transaction commits, so a rollback keeps
  the rows and the file. After a commit, without the `:purge_blob` trigger,
  the blob stays `:purging` until `purge_marked/2` or the sweep purges it.
- A detach that is rolled back leaves the attachment row, and the blob keeps
  its old `updated_at`.

Attach outside your own transactions where you can.

## How a blob resource finds its attachment resources

A purge and the sweep read every attachment resource of the blob resource.
There is nothing to configure: each attachment resource defines a module
`AshStorage.Registry.Attachments.<YourResource>` when it compiles, and the
blob resource lists those modules when it needs them.

- In a release these modules are loaded at boot, so every attachment resource
  is known from the start.
- An attachment resource defined while the VM runs, in IEx, a test, or through
  a code reload, is known at once.
- An attachment resource that another OS process compiles into a running VM,
  such as `mix compile` in a second terminal while `iex -S mix` runs, is
  known within a second.

A purge that misses an attachment resource on Postgres fails on its foreign
key, and the blob stays `:purging`; the next purge that sees the resource puts
it back to `:stored`.
