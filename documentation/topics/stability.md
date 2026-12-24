# What is stable in 1.x

AshStorage follows semantic versioning from 1.0. This page lists what a
1.x release keeps working as it is, and what it may change. A change to
anything in the first part comes in 2.0, with an entry in a migration
guide; a 1.x release may add to it, such as a new function, a new option
or a new field, without breaking what is there.

What this page lists is what 1.x keeps. Something the documentation
shows that the page does not list, such as a function without a
description, is not covered.

A fix for a security problem, or for behaviour that contradicts the
documentation, may change something listed here in a 1.x release. The
changelog says so when it does.

## What 1.x keeps

### Modules and functions

These modules and functions, with the arguments, return values and
errors their documentation describes:

- `AshStorage`, the extension of a host resource, and
  `AshStorage.generate_key/0`
- `AshStorage.BlobResource` and `AshStorage.AttachmentResource`
- `AshStorage.Operations`: `attach/4`, `blob_url/2`, `detach/3`,
  `detach_all/3`, `download/2`, `ensure_variant/4`,
  `prepare_direct_upload/3`, `prune_variants/2`, `purge/3`,
  `purge_marked/2`, `run_analyzer/3`, `sign_blob_id/4`,
  `stream_download/2` and `sweep/2`
- `AshStorage.Changes.Builtins`: `attach_file/2` and `attach_blob/2`
- `AshStorage.Info`: `attachment/2`, `attachments/1`,
  `has_one_attachments/1`, `has_many_attachments/1`, `max_size/1`,
  `record_type/1`, `service_for_attachment/2`, `serve_through/2`, and the
  `storage*` functions for the `storage` section, with
  `storage_blob_resource/1`. Of the attachment definitions they return,
  the fields `name`, `type`, `service`, `dependent`, `max_size` and
  `content_types`, and the `name` of each of `variants` and `analyzers`
- `AshStorage.Analyzer` and `AshStorage.Variant`, with `accept?/1`
  and `transform/4`
- `AshStorage.Service`, `AshStorage.Service.Context` and its `new/2`,
  `AshStorage.Service.Source` with `new/2`, `stream/1`, `binary/1` and
  `checksum/2`, `AshStorage.Service.UrlOptions` with
  `content_disposition/1` and `lifetime/2`, and `AshStorage.Service.Conformance`, used as
  its documentation shows
- `AshStorage.Services`: `child/2`, `fetch/3`, `fetch!/3`, `names/1` and
  `validate!/1`
- `AshStorage.BlobState`: `fetch_ext/2`, `update_ext/4` and
  `update_service/3`
- the services `AshStorage.Service.Disk` and `AshStorage.Service.Mirror`,
  with the options they document
- `AshStorage.Service.Test`, with `start/1`, `reset!/1`, `exists?/1`,
  `exists?/2`, `list_keys/1`, `download/2` and `put_direct/2`
- `AshStorage.DirectUpload`, `AshStorage.DirectUpload.Request` and
  `AshStorage.DirectUpload.Target`
- `AshStorage.Error` and the exceptions under it
- `AshStorage.Checks.AshStorageInteraction`
- `AshStorage.Plug.Blobs`, `AshStorage.Plug.DiskServe` and
  `AshStorage.Plug.DiskUpload`
- `AshStorage.Key`: `extension/1` and `validate/1`
- the tasks `mix ash_storage.sweep` and `mix ash_storage.variants.prune`,
  with the options they document

The fields of these structs:

| Struct | Fields |
|---|---|
| `AshStorage.Service.Context` | `service`, `blob_resource`, `blob`, `state`, `resource`, `attachment`, `actor`, `tenant`, `service_opts`, `parents` |
| `AshStorage.Service.Source` | `body`, `byte_size`, `checksum`, `content_type`, `filename`, `path` |
| `AshStorage.Service.UrlOptions` | `disposition`, `filename`, `content_type`, `expires_in` |
| `AshStorage.DirectUpload` | `signed_blob_id`, `signed_blob_id_expires_at`, `url`, `method`, `headers`, `fields`, `expires_at` |
| `AshStorage.DirectUpload.Request` | `byte_size`, `checksum`, `content_type`, `filename`, `max_size`, `expires_in` |
| `AshStorage.DirectUpload.Target` | `url`, `method`, `headers`, `fields`, `expires_at`, `checksum_algorithm` |

### DSL sections and options

The sections, entities and options of the three extensions, as this
table lists them:

| Extension | Section or entity | Options |
|---|---|---|
| [`AshStorage`](../dsls/DSL-AshStorage.md) | `storage` | `service`, `serve_through`, `attachment_resource` |
| | `has_one_attached` | `name`, `service`, `serve_through`, `dependent`, `path`, `max_size`, `content_types` |
| | `has_many_attached` | the options of `has_one_attached`, and `sort` |
| | `analyzer`, in either | `name`, `module`, `analyze` |
| | `variant`, in either | `name`, `module`, `generate`, `version` |
| [`AshStorage.BlobResource`](../dsls/DSL-AshStorage.BlobResource.md) | `blob` | `grace_period`, `variant_timeout`, `signing_secret`, `base_url`, `app_url_lifetime` |
| | `services`, and `service` in it | `name`, `definition` |
| [`AshStorage.AttachmentResource`](../dsls/DSL-AshStorage.AttachmentResource.md) | `attachment` | `blob_resource` |
| | `belongs_to_resource` | `name`, `resource`, `attribute_type` |
| | `host` | `record_type`, `resource` |

The application configuration of services that `AshStorage.Services`
describes, and `config :ash_storage, default_max_size:`.

### Generated names

What the extensions add to a resource, under these names:

- on a host, for each attachment `<name>`: the relationship `<name>`; the
  calculation `<name>_url` for a `has_one_attached` or `<name>_urls` for a
  `has_many_attached`, and `<name>_<variant>_url` or
  `<name>_<variant>_urls` for each of its variants; the actions
  `attach_<name>`, with the arguments `io`, `filename`, `content_type`
  and `metadata`, and `detach_<name>` and `purge_<name>`, with the
  arguments `blob_id` and `all`. They return the record with metadata
  under these keys: `<name>_blob` and `<name>_attachment` from
  `attach_<name>`, and from an action with `attach_file/2` or
  `attach_blob/2` for that attachment; `<name>_detached` from
  `detach_<name>`; `<name>_purged` from `purge_<name>`
- on a blob resource: the attributes `filename`, `metadata`,
  `content_type`, `byte_size` and `analysis`; the relationships
  `source_blob` and `variants`; the actions `:create_blob`, `:read_blobs`,
  `:destroy_blob`, `:update_blob`, `:mark_for_purge`,
  `:complete_analysis`, `:create_variant`, `:run_pending_analyzers`,
  `:generate_variant`, `:purge_blob` and `:sweep_blob`; and the identities
  `:unique_key` and `:unique_variant`
- on an attachment resource: the attribute `name`; the relationship
  `blob` and one `belongs_to` per `belongs_to_resource`; the actions
  `:create_attachment`, `:read_attachments` and `:destroy_attachment`
- the AshOban triggers by name: the library enqueues its jobs on the
  triggers named `:purge_blob`, `:run_pending_analyzers` and
  `:generate_variant`, each running the action of its name; and
  `:sweep_blob` is the name of the scheduled trigger the guides have an
  application add to sweep unattached blobs, running the action of its
  name

The names, arguments and metadata keys stay; what an action does inside,
its changes, does not (see below).

### Stored formats

What the library writes and reads back, so that rows and files written by
one 1.x release are read by every later one:

- the columns of the blob and attachment resources that
  [Database](database.md) describes, and the values of `state` and
  `variant_status` it lists
- the keys of a blob's `ash_storage` map: `"v"`, the version;
  `"analyzers"`, each analyzer's status by name; `"service"`, the state
  of the blob's service; `"ext"`, the namespaces of
  `AshStorage.BlobState`; `"upload"`, the window of a prepared direct
  upload; and `"variant"` on a variant's row. A later 1.x release reads a
  map of an earlier version
- storage keys as `AshStorage.Key.validate/1` accepts them and
  `AshStorage.generate_key/0` makes them. A stored key is never changed;
  which extension a new key gets can change with the `MIME` library
- the tokens that start with `v1.`: of the URLs `AshStorage.Plug.Blobs`,
  `AshStorage.Plug.DiskServe` and `AshStorage.Plug.DiskUpload` accept,
  and of signed blob ids. A token issued by one 1.x release is accepted
  by a later one until it expires
- variant digests that start with `v1:`

A 1.x release may add a column, an index or a generated action, which
shows as a new migration when the application generates its migrations.
It does not remove or rename a column that [Database](database.md)
describes.

### Behaviours

The callbacks of each behaviour, with the arguments and return values
their documentation describes:

| Behaviour | Callbacks |
|---|---|
| `AshStorage.Service` | `capabilities/1`, `upload/3`, `stream/3`, `head/2`, `delete/2`; optional `url/3`, `direct_upload/3` and `validate_options/2` |
| `AshStorage.Analyzer` | `accept?/1`, `analyze/2` |
| `AshStorage.Variant` | `accept?/1`, `transform/4` |

A 1.x release may add an optional callback. To `AshStorage.Service` it
does so with a default that `use AshStorage.Service` gives, so a service
has to `use` it rather than only set the behaviour.

The capabilities a service grants form a closed list: `:direct_upload`,
`:logical_checksum`, `:range`, `:url` and `:url_disposition`. A 1.x
release does not remove one or change what it means. Adding one is a
change to the behaviour as well: a service that does not grant a new
capability keeps working as it did.

### Errors

The exceptions in `AshStorage.Error`, their Ash error classes and their
fields:

| Exception | Class | Fields |
|---|---|---|
| `AshStorage.Error.NotFound` | `:invalid` | `service`, `operation`, `key` |
| `AshStorage.Error.Denied` | `:forbidden` | `service`, `operation`, `key`, `reason` |
| `AshStorage.Error.Unavailable` | `:unknown` | `service`, `operation`, `key`, `reason` |
| `AshStorage.Error.Invalid` | `:invalid` | `service`, `operation`, `key`, `reason` |
| `AshStorage.Error.ChecksumMismatch` | `:invalid` | `service`, `operation`, `key`, `algorithm`, `expected`, `actual` |
| `AshStorage.Error.Unsupported` | `:framework` | `service`, `operation`, `key`, `capability`, `reason` |
| `AshStorage.Error.UnknownService` | `:framework` | `blob_resource`, `name`, `reason` |
| `AshStorage.Error.NotDeclared` | `:invalid` | `resource`, `kind`, `name` |
| `AshStorage.Error.VariantUnavailable` | `:invalid` | `blob_id`, `variant`, `reason`, `detail` |
| `AshStorage.Error.PurgeRefused` | `:invalid` | `blob_id`, `reason` |

The `reason` values each module documents stay, with their meaning:
`:not_declared`, `:not_defined` and `:not_configured` for
`UnknownService`; `:in_progress` and `:transform_failed` for
`VariantUnavailable`; `:in_use` and `:file_not_deleted` for
`PurgeRefused`.

So do the reasons the library itself gives in `AshStorage.Error.Invalid`:

- the reasons of `AshStorage.Key`: `:not_a_binary`, `:empty`,
  `:too_long`, `:absolute`, `:trailing_slash`, `:empty_segment`,
  `:dot_segment`, `:parent_segment`, `:trailing_dot` and
  `:invalid_character`
- `:taken`, for a key another file has
- `:not_attachable`, for a blob that `AshStorage.Operations.sign_blob_id/4`
  will not sign
- `:malformed_checksum` and `:unknown_checksum_algorithm`, for a checksum
  that cannot be read
- `{:service_cycle, name}`, for a service reached again through
  `AshStorage.Services.child/2`
- `{:tenancy_mismatch, detail}`, from a sweep or a prune, and
  `{:host_not_loaded, detail}` and `{:not_a_storage_host, detail}`, from a
  prune

In a tuple, the first element is kept; `detail` is text, which is not.

The `reason` of an error a service returns, a status, an error code of
the provider or a POSIX error, is what the provider reported, and is not
part of this list.

### Plug options

| Plug | Options |
|---|---|
| `AshStorage.Plug.Blobs` | `:blob_resource`, `:inline`, `:max_lifetime_seconds`, `:redirect`, `:variant_wait_seconds` |
| `AshStorage.Plug.DiskServe` | `:root`, `:secret`, `:max_lifetime_seconds`, `:inline`, `:content_type_fallback`, `:cache_control` |
| `AshStorage.Plug.DiskUpload` | `:service`, `:blob_resource`, `:max_lifetime_seconds` |

with the status codes and headers their documentation gives for each
response.

## What 1.x does not cover

A 1.x release may change these without notice:

- the text of error messages and log lines. Match an error on its module
  and fields, not on its message
- modules and functions hidden from the documentation (`@moduledoc false`
  or `@doc false`), even when they can be called, such as the modules
  whose names start with AshStorage.Pipeline, AshStorage.Calculations,
  AshStorage.Transformers or AshStorage.Verifiers, and those under
  AshStorage.Changes other than `AshStorage.Changes.Builtins`
- the shape of the internal actions the extensions generate, those of
  the blob and attachment resources: their changes, arguments, accepted
  attributes and the transactions they run in. Call
  `AshStorage.Operations` and the host's actions rather than these
- the changes inside the host's `attach_<name>`, `detach_<name>` and
  `purge_<name>` actions, beyond their names, arguments and metadata keys
- the fields of an attachment definition other than those listed above,
  and the modules of the definition structs
- the private attributes and calculations of a blob or attachment
  resource that are not listed above, such as `sweepable` and
  `variant_due`
- the modules named AshStorage.Registry.Attachments.* that an attachment
  resource generates
- `AshStorage.Service.S3` and `AshStorage.Service.AzureBlob`. They are
  part of the package today, and are to move into separate packages,
  whose names are to be decided
- anything a module's documentation marks as internal
- the state a bundled service keeps in a blob's `"service"` entry, which
  only that service reads
- the providers' behaviour: what S3, Azure Blob Storage or a compatible
  server accept is up to them
