# Database

`AshStorage.BlobResource` and `AshStorage.AttachmentResource` add attributes,
identities, relationships and actions to two resources of yours. On
AshPostgres each is a table, and `mix ash_postgres.generate_migrations`
creates it. This page lists what goes into the tables, the rules for deleting
rows, and the indexes to add.

## The blob table

One row per stored file. The resource declares one primary key attribute, of
any name and type; everything that refers to a blob takes its type.

| Column | Type | Null | Default | Visibility |
|---|---|---|---|---|
| `key` | `text` | no | | private |
| `filename` | `text` | no | | public, writable |
| `content_type` | `text` | yes | | public |
| `byte_size` | `bigint` | yes | | public |
| `checksum` | `text` | yes | | private |
| `service_name` | `text` | no | | private |
| `metadata` | `jsonb` | yes | `{}` | public, writable |
| `analysis` | `jsonb` | no | `{}` | public |
| `ash_storage` | `jsonb` | no | `{}` | private |
| `state` | `text` | no | `stored` | private |
| `pending_analyzers` | `boolean` | no | `false` | private |
| `variant_of_blob_id` | the key's type | yes | | private |
| `variant_name` | `text` | yes | | private |
| `variant_digest` | `text` | yes | | private |
| `variant_status` | `text` | yes | | private |
| `inserted_at` | `timestamp` | no | now | private |
| `updated_at` | `timestamp` | no | now | private |

"Public" attributes are visible to API layers and readers; "writable" ones may
be accepted by actions you declare. Private attributes are on the records your
code loads but nowhere else: not in API layers, filters from outside, or the
input of any action. Expose one with a calculation if you need to, such as
`calculate :stored_checksum, :string, expr(checksum), public?: true`. A direct upload's
`byte_size` is the declared size until the upload is confirmed, and then
the size the service reports. `checksum` is `"sha256:<base64>"`
for a file the library uploads, `"md5:<base64>"` for a direct upload, and
`NULL` for a blob of a service that does not grant `:logical_checksum`; a
value without a tag, written before the tag, is an MD5. See
[Checksum verification](checksum-verification.md).

What the other columns hold:

- `metadata`: the caller's metadata, which the library does not change;
- `analysis`: what each analyzer found, by analyzer name, and on a variant's
  row what its transform returned besides the content type and filename,
  under `"transform"`;
- `ash_storage`: the library's bookkeeping on the blob, a map with a
  version, `"v"`, each analyzer's status under `"analyzers"`, by name, the
  state of the blob's service under `"service"`, which
  `AshStorage.BlobState.update_service/3` rewrites, and the state
  extensions keep through `AshStorage.BlobState` under `"ext"`;
  on a variant's row, the token of the call that generates it, or the
  reason it failed, under `"variant"`;
- `variant_of_blob_id`, `variant_name`, `variant_digest`: on a variant's row,
  its source blob, the variant's name, and a digest of its definition;
- `variant_status`: on a variant's row, `ready` once its file is stored,
  and `pending`, `processing`, `failed` or `not_applicable` before or
  instead; `NULL` on a source blob. Until a variant row is marked for
  purge, its `state` is `stored` when it is `ready` and `pending` otherwise;
- `inserted_at`, `updated_at`: added unless the resource declares attributes
  of those names, which it then keeps.

**Identities**, each unique within a tenant:

- `:unique_key` on `service_name` and `key`: a key names one file on a
  service;
- `:unique_variant` on `variant_of_blob_id`, `variant_name` and
  `variant_digest`: a source has one variant per name and definition.

**Relationships:** `source_blob` (a variant to its source) and `variants`,
both public; `variants` holds the ready variants only. The private
`all_variants` holds every variant row, for the purge of the source.

**Actions:** `:create_blob`, `:read_blobs`, `:destroy_blob`, `:update_blob`,
`:mark_for_purge`, `:complete_analysis`, `:create_variant`,
`:run_pending_analyzers`, `:generate_variant` and `:purge_blob`. None is
primary, and a resource that declares an action under one of these names does
not compile. A resource that declares no primary read gets a primary `:read`
with the pagination of `defaults [:read]`, so that `Ash.read/2`, `Ash.get/3`
and loads work; a primary read you declare, or `defaults [:read]`, replaces
it. A read named `:read` that is not primary, on a resource without a primary
read, does not compile. The background jobs run on the AshOban triggers named
`:purge_blob`, `:run_pending_analyzers` and `:generate_variant`, each on
the action of its name; see `AshStorage.BlobResource`.

### Lifecycle

`state` says where a blob is:

| State | Meaning |
|---|---|
| `pending` | created by `AshStorage.Operations.prepare_direct_upload/3`, or by an attach just before it uploads; the file may not be in the service yet |
| `stored` | the file is in the service |
| `purging` | marked when its last attachment row went, or by the sweep; `:purge_blob` deletes the files and the rows, in the trigger's job, after the marking action, or through `AshStorage.Operations.purge_marked/2` |

An attach that uploads a file creates its blob `pending`, uploads, and makes
it `stored`, all before the action's transaction; if the action fails, the
blob is purged again. An attach that adopts a `pending` blob confirms the
upload and makes it `stored`, or deletes the upload and leaves the row
`pending` when it does not match what was declared; a `purging` blob cannot be attached. The one
way back from `purging` is a purge that finds an attachment row still
referencing the blob: it refuses the blob, puts it back to `stored` and logs
a warning. `AshStorage.Operations.purge_marked/2` purges the `purging` blobs
no job took care of. `pending_analyzers` says that an analyzer job still has
work on the blob; a variant row that is `pending`, or `processing` past the
`variant_timeout`, is one a variant job still has to generate.

A `pending` or `stored` blob that no attachment row references, such as a
detached blob or a direct upload that was never attached, stays until
`AshStorage.Operations.sweep/2` marks and purges it, once its `updated_at` is
older than the blob resource's `grace_period` (48 hours by default). A
detach stamps `updated_at`, so the grace period starts again there. See
[Purging and cleanup](purging-and-cleanup.md).

### Field policies

Field policies on the blob and attachment resources are not supported; see
[Authorization and multitenancy](authorization.md#not-covered).

## The attachment table

One row per file attached to a record.

| Column | Type | Null | Visibility |
|---|---|---|---|
| `name` | `text` | no | public |
| `blob_id` | the blob key's type | no | private |
| `single` | `boolean` | yes | private |
| `inserted_at` | `timestamp` | no | private |
| `<name>_id`, per `belongs_to_resource` | the host key's type (`attribute_type:`) | yes | private |
| `record_type`, `record_id`, when polymorphic | `text` | no | private |

`single` is `true` on the row of a `has_one_attached` and `NULL` on the rows
of a `has_many_attached`. `inserted_at` is added unless the resource declares
an attribute of that name. A polymorphic row stores the host's record type, as
its `host` entry lists it (`AshStorage.Info.record_type/1`), in `record_type`,
and the host's key as text in `record_id`; the host's key has to be a UUID,
an integer or a string. A key of a custom type whose stored text differs from
what `to_string/1` gives for it is not supported.

**Identities**, each unique within a tenant, allow one row per record and name
of a `has_one_attached`: `:unique_single_<name>` on `<name>_id`, `name` and
`single` for each `belongs_to_resource`, or `:unique_single_record` on
`record_type`, `record_id`, `name` and `single`.

**Relationships:** `blob`, and one per `belongs_to_resource`, all public.

**Actions:** `:create_attachment`, `:read_attachments` and
`:destroy_attachment`, none primary, and the primary `:read` as on the blob
resource.

## Uniqueness

The identities are unique within a tenant, while the service's key space is
shared by every tenant; [Storage keys](storage-keys.md#choosing-keys-with-path)
says how to choose keys under multitenancy and how a key that is taken fails
an attach.

## Deletion rules

| Foreign key | Rule | What enforces it |
|---|---|---|
| attachment `blob_id` → blob | a blob that an attachment uses cannot be deleted | the default foreign key; AshStorage removes the rows first, and `:purge_blob` refuses a blob that a row references |
| blob `variant_of_blob_id` → source blob | a source that has variants cannot be deleted | the default foreign key; AshStorage removes the variants first |
| attachment `<name>_id` → host | any rule | with `dependent: :purge` or `:detach`, AshStorage removes the rows before the host; with `dependent: false`, the rule decides |

Leave `on_delete` unset on `reference :blob` and `reference :source_blob`. The
database then refuses to delete a blob in use, and AshStorage, which removes
attachment rows and variants before their blob, never asks it to. A resource
that sets `on_delete: :delete` or `:nilify` on either reference does not
compile: those rules would delete or orphan rows behind the library, and leave
their files in the service.

For the host reference, `references do reference :post, on_delete: ... end`
on the attachment resource sets the owner foreign key's rule. With
`dependent: :purge` or `:detach`, AshStorage removes a record's attachment
rows before the record is deleted, in the same transaction, so a destroy works
whatever the rule says, and a destroy that fails keeps the rows. With
`dependent: false` AshStorage does nothing, and the rule decides:

| Owner foreign key (`ON DELETE`) | `on_delete` | Destroying a record with a `dependent: false` attachment |
|---|---|---|
| `NO ACTION` (the default), `RESTRICT` | unset, `:restrict` | fails while the attachment row exists |
| `CASCADE` | `:delete` | removes the attachment row; the blob and its file stay |
| `SET NULL` | `:nilify` | keeps the attachment row without an owner; the blob and its file stay |

## Indexes

The identities' unique indexes are generated with the tables. They also serve
the library's lookups: a key by service, a variant by its source, and a host's
attachment rows by owner and name, also for a polymorphic resource, whose
lookup compares `record_id` with the host's key as text. Add these to the
`postgres` block of each resource; `mix ash_postgres.generate_migrations`
creates them:

```elixir
defmodule MyApp.StorageBlob do
  use Ash.Resource,
    domain: MyApp.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage.BlobResource]

  postgres do
    table "storage_blobs"
    repo MyApp.Repo

    custom_indexes do
      # the purge job's scheduler: blobs left to it, in key order
      index [:id], name: "storage_blobs_purging_index", where: "state = 'purging'"
      # the analyzer job's scheduler
      index [:id], name: "storage_blobs_pending_analyzers_index", where: "pending_analyzers"
      # the variant job's scheduler
      index [:id],
        name: "storage_blobs_variant_due_index",
        where: "variant_status IN ('pending', 'processing')"
    end
  end

  blob do
  end

  attributes do
    uuid_primary_key :id
  end
end
```

```elixir
defmodule MyApp.StorageAttachment do
  use Ash.Resource,
    domain: MyApp.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage.AttachmentResource]

  postgres do
    table "storage_attachments"
    repo MyApp.Repo

    references do
      reference :post, on_delete: :nilify
    end

    custom_indexes do
      # the check whether another attachment still uses a blob, before the
      # blob is purged, and the foreign key when a blob is deleted
      index [:blob_id]
    end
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

The three partial indexes keep the schedulers' reads cheap when few blobs
await a job. Name them after your table.

`AshStorage.Operations.sweep/2` reads the blobs to purge with the first of
them, finds the unattached ones in one query over the blob and attachment
tables, and checks each blob it marks through the attachment tables'
`blob_id` indexes. An index on the blobs' age does not help that query once
most blobs are older than the grace period, so none is suggested.

## Data layers without foreign keys or unique indexes

On ETS and Mnesia nothing refuses deleting a blob that an attachment still
uses: only destroying through AshStorage keeps the rows consistent. Without
transactions, a destroy that fails after AshStorage removed the record's
attachment rows leaves the record without them, and leaves each blob it
marked for purge `purging` with its file, for
`AshStorage.Operations.purge_marked/2`. A
purge deletes each file before its row there, so a file that cannot be
deleted keeps its row. Loading a polymorphic
attachment costs one read per host record on ETS, since the relationship
joins on no attribute. Ash checks
the identities in a `before_action` hook of every create and update, through
the resource's primary read, so a primary read that hides rows hides them
from the check, and an update action you declare on a blob or attachment
resource needs `require_atomic? false`.

On ETS rows are not locked either: the lock AshStorage takes on a blob's
row is a plain read. A variant's claim is therefore not exclusive there:
two calls that generate one variant at the same moment can both generate
it, and, where both pass the identity check before either writes, both
insert a row for it. On Mnesia the claim runs in a transaction that locks
the blob resource's table, so one call generates the variant.
