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
them; they are put back to `:stored`. Each entry of `errors` is a
`{blob_id, reason}` for a blob that stays `:purging`, and is also logged.
Call it on a schedule when there is no `:purge_blob` trigger: it purges what
a failed purge left `:purging` and what was marked inside a transaction you
opened. `sweep/2` calls it first.

## The sweep

Some blobs are never marked, because they never lose an attachment row: they
never had one, or a detach removed it.

- a direct upload that was prepared and never attached;
- the blob of a direct upload whose attach failed: the blob stays `:stored`,
  so that the client can attach it again;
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
| `restored` | `:purging` blobs that an attachment row references, put back to `:stored` |
| `errors` | `{blob_id, reason}` for each blob that could not be marked or purged |

`dry_run?: true` counts `purging` and `unattached` and changes nothing.

One call sweeps one tenant, the one in its options; with context
multitenancy, call it once per tenant. A blob resource whose multitenancy
differs from one of its attachment resources' is refused with an error, since
a tenant's sweep could not see every row that references a blob.

On Postgres the sweep finds the qualifying blobs in one query, through the
blob resource's private calculation `sweepable`. On ETS and Mnesia it reads
the blobs by state and age and looks each one up in the attachment resources.

## The grace period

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
| S3 direct upload by `PUT` | 24 hours |
| S3 direct upload by `POST` form | 1 hour |
| Azure Blob Storage direct upload | 900 seconds by default, `:direct_upload_expires_in` |
| Disk direct upload | does not expire (the URL is not signed) |
| Signed blob id | a day by default, never longer than the grace period |

A signed blob id cannot be issued for longer than the grace period: a
lifetime over it is refused. When the grace period is lowered, an id signed
under the longer one is refused if its lifetime, from when it was signed to
when it expires, is over the new grace period; an id with a shorter lifetime
stays valid. Signing an id for a blob that no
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

## Services whose options are not all on the blob row

A purge that starts from the blob row, the trigger's job, `purge_marked/2`
and the sweep, has only the service options stored on the row. The purge that
a host's action runs itself, without the trigger, also has the host's.

- `AshStorage.Service.Mirror` stores none of its `:services`
  ([ash_storage#78](https://github.com/ash-project/ash_storage/issues/78)).
  The sweep cannot delete its files: such a blob stays `:purging` and is
  listed in `errors` on every run. Leave the `:purge_blob` and `:sweep_blob`
  triggers off, do not purge inside your own transactions, and do not run the
  sweep; or configure a module of yours as the service that calls `Mirror`
  with the `:services` from your configuration on every call, as the
  `AshStorage.Service.S3` docs show for credentials.
- S3 and Azure: pass `:access_key_id_env` and `:secret_access_key_env`, or
  `:account_key_env` or `:sas_token_env`, instead of the values. The names
  are stored, and the purge reads the variables.
- A service of your own: list every option `delete/2` needs in
  `service_opts_fields/0`, or read it when the service is called. A
  `delete/2` that does not fail without an option deletes in the wrong place
  and reports success. `delete/2` must return `:ok` for a key that holds no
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
