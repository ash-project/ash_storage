# Authorization and multitenancy

This guide covers how AshStorage works with Ash policies and multitenancy: where
a file operation is authorized, which policies to put on the blob and attachment
resources, what readers see, and what background jobs run as.

## The rule

A file operation is authorized at the host resource's action: `attach_<name>`,
`detach_<name>`, `purge_<name>`, an action of the application's with
`attach_file/2` or `attach_blob/2`, or the host's destroy. The policies of the
host resource decide who may do it.

What the library does after that, it does with the caller's actor, tenant and
`authorize?`, and with the private context `%{ash_storage?: true}`. Those are
the library's calls:

- its calls to blob and attachment rows: storing, analyzing, linking,
  replacing and purging a file, generating variants, and the background jobs;
- an analyzer job's read of the host record and its write of the analyzer's
  `write_attributes`;
- on a read that generates a variant on demand for its URL, the create of that
  variant's blob;
- the blob that `AshStorage.Operations.prepare_direct_upload/3` creates.

The policy check `AshStorage.Checks.AshStorageInteraction` matches that private
context. It is never on the caller's call to a host action, nor on a reader's
loads, and Ash does not pass private context on to the actions a marked call
runs in turn.

## Recommended policies

Give the blob and attachment resources a bypass for the library's calls, and let
everyone else read the rows only through the host record:

```elixir
defmodule MyApp.StorageBlob do
  use Ash.Resource,
    domain: MyApp.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshStorage.BlobResource, AshOban]

  postgres do
    table "storage_blobs"
    repo MyApp.Repo
  end

  blob do
    signing_secret {MyApp.Secrets, :blob_signing_secret, []}
  end

  oban do
    triggers do
      trigger :run_pending_analyzers do
        action :run_pending_analyzers
        read_action :read_blobs
        where expr(pending_analyzers == true)
        scheduler_cron "* * * * *"
        # the actor a job runs as when the call that enqueued it stored none
        default_actor %{role: :system}
        scheduler_module_name MyApp.StorageBlob.RunPendingAnalyzersScheduler
        worker_module_name MyApp.StorageBlob.RunPendingAnalyzersWorker
      end
    end
  end

  policies do
    # the library's calls
    bypass AshStorage.Checks.AshStorageInteraction do
      authorize_if always()
    end

    # AshOban's reads of the blobs a trigger runs on
    bypass AshOban.Checks.AshObanInteraction do
      authorize_if always()
    end

    # reads through the attachment that uses the blob, and of its variants
    policy action_type(:read) do
      authorize_if accessing_from(MyApp.StorageAttachment, :blob)
      authorize_if accessing_from(MyApp.StorageBlob, :variants)
    end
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
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshStorage.AttachmentResource]

  postgres do
    table "storage_attachments"
    repo MyApp.Repo
  end

  attachment do
    blob_resource MyApp.StorageBlob
    belongs_to_resource :post, MyApp.Post
  end

  policies do
    bypass AshStorage.Checks.AshStorageInteraction do
      authorize_if always()
    end

    # reads through the post the attachment belongs to
    policy action_type(:read) do
      authorize_if accessing_from(MyApp.Post, :cover_image)
    end
  end

  attributes do
    uuid_primary_key :id
  end
end
```

The host resource authorizes the file operations like any other action. The
bypass on the host resource is for the analyzer job's write-back, which is the
only marked call to a host resource:

```elixir
defmodule MyApp.Post do
  use Ash.Resource,
    domain: MyApp.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshStorage]

  postgres do
    table "posts"
    repo MyApp.Repo
  end

  storage do
    service {AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}
    blob_resource MyApp.StorageBlob
    attachment_resource MyApp.StorageAttachment

    has_one_attached :cover_image do
      analyzer MyApp.ImageDimensions,
        analyze: :oban,
        write_attributes: [width: :cover_width]
    end
  end

  policies do
    # the analyzer job's read of the post and its :write_analyzer_attributes update
    bypass AshStorage.Checks.AshStorageInteraction do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if always()
    end

    policy action_type(:create) do
      authorize_if actor_present()
    end

    # attach_cover_image, detach_cover_image, purge_cover_image and
    # set_cover_image are updates
    policy action_type([:update, :destroy]) do
      authorize_if expr(author_id == ^actor(:id))
    end
  end

  attributes do
    uuid_primary_key :id
    attribute :title, :string, allow_nil?: false, public?: true
    attribute :author_id, :string, allow_nil?: false, public?: true
    attribute :cover_width, :integer, public?: true
  end

  actions do
    defaults [:read, :destroy, create: [:title, :author_id]]

    update :set_cover_image do
      require_atomic? false
      argument :cover_image_signed_id, :string, allow_nil?: true, sensitive?: true
      change attach_blob(:cover_image, argument: :cover_image_signed_id)
    end
  end
end
```

With these, the author of a post can attach, replace and remove its cover image,
whoever can read the post can load `cover_image`, its blob and
`cover_image_url`, and nobody can read or change blob and attachment rows
directly.

Leave out the `AshOban` parts of the blob resource if it has no triggers, and
the host's bypass if none of its analyzers has `analyze: :oban` and
`write_attributes`.

## Why the bypass matters

The bypass is needed for the library to work correctly, not only to lock the
rows down. Without it, every library call is authorized as the caller, and sees
only the rows the caller's policies let it read. A read policy that filters
attachment rows by owner, for example, hides rows from the library too:
replacing a record's file looks for its current attachment as the caller, and
does not find one the caller may not read.

Before it deletes a blob, the library checks whether another attachment still
uses it; that check counts every row in the caller's tenant, whatever the
caller may read.

## Generated actions

On the host resource, AshStorage generates update actions:

- `attach_<name>`, `detach_<name>` and `purge_<name>` for each attachment,
  which the application calls and protects like any other actions;
- `:write_analyzer_attributes` when one of its analyzers declares
  `write_attributes`. It is not public (`public?: false`), so API extensions do
  not expose it, and only the analyzer job is meant to call it. It accepts no
  input and sets only the attributes those analyzers name.

On the blob and attachment resources, AshStorage generates the actions it calls
itself, listed in `AshStorage.BlobResource` and
`AshStorage.AttachmentResource`. None of them is primary. The library is their
only intended caller, which is what the bypass and the absence of other
policies for them express. When a blob or attachment resource declares no
primary read, AshStorage also adds a primary `:read` with the pagination of
`defaults [:read]`, which the library does not call.

A policy for `action_type(:read)` covers the library's reads (`:read_blobs`,
`:read_attachments`) and the primary read alike. A policy for `action(:read)`,
or for `action(:destroy)`, covers only the actions you declare under that name,
not the library's.

## Direct uploads

`AshStorage.Operations.prepare_direct_upload/3` creates a blob before there is
a host record or a host action, so nothing in front of it authorizes the
caller, and its create is one of the library's calls. Authorize the caller in
the code that calls it, for example against the action that will attach the
blob:

```elixir
defmodule MyApp.Uploads do
  def prepare_cover_image(%MyApp.Post{} = post, actor, filename) do
    if Ash.can?({post, :set_cover_image}, actor) do
      AshStorage.Operations.prepare_direct_upload(MyApp.Post, :cover_image,
        filename: filename,
        actor: actor
      )
    else
      {:error, :forbidden}
    end
  end
end
```

The result carries a signed blob id, which the client sends to
`set_cover_image` once the file is uploaded. The action is authorized as any
update of the post. With the bypass, `attach_blob/2` reads the blob the id
names whatever the caller could read: the id is what entitles the caller to
the blob. It is signed for `MyApp.Post`'s `:cover_image` and expires, so a
caller cannot attach a blob by its key, nor with an id signed for another
attachment, and a caller who holds a valid id can attach the blob to any post
it may update until the id expires. With `bind_actor?: true` the id also
needs the actor it was prepared for. See
[Direct uploads](direct-uploads.md#signed-blob-ids).

## Reads

A reader's loads of `cover_image`, its blob and its variants follow the
reader's policies, and so do the URL calculations: `cover_image_url` and the
other generated URL calculations load the attachment rows and blobs behind them
with the reader's authorization.

- A row a filter policy hides gives no URL: `nil` for a `_url` calculation,
  and no entry, or `nil` when only the blob is hidden, for a `_urls` one.
- A policy that cannot be turned into a filter, such as
  `actor_attribute_equals/2`, fails the whole read with `Ash.Error.Forbidden`
  instead of hiding the row. Prefer `accessing_from` and filter policies for
  reads.
- A variant generated on demand for its URL is created as one of the library's
  calls, so the reader needs no policy for it.

## Background jobs

The analyzer, variant and purge jobs carry the actor and tenant of the call
that enqueued them.

- The actor is stored only when the trigger, or `config :ash_oban,
  :actor_persister`, has an actor persister. Otherwise the job runs with no
  actor, or with the trigger's `default_actor` (AshOban 0.8.11 or later), as in
  the blob resource above. Give the `:run_pending_variants` and `:purge_blob`
  triggers the same `default_actor` when you have them.
- AshOban marks its read of the blob a trigger runs on, and
  `AshOban.Checks.AshObanInteraction` matches that mark; the library's calls in
  the job carry AshStorage's marker.
- An analyzer with `write_attributes` writes to the host record through
  `:write_analyzer_attributes`, as the job's actor. A host with policies has
  to allow the job's read and that update, with the bypass above or with
  policies for that action and the read. A write the policies refuse is
  recorded in the analyzer entry's `"write_error"`;
  [Analyzers](analyzers.md) lists which failures are recorded and which fail
  the job.

## Multitenancy

The tenant comes from the host call, and the library passes it to every call it
makes, including the jobs it enqueues.

- A host, blob and attachment resource with the same strategy work together,
  and so does a multitenant host over blob and attachment resources without
  multitenancy.
- A host without multitenancy over a blob or attachment resource that requires
  a tenant works only if the calls that use those resources pass one:
  attaching, detaching and purging files, loading files and their URLs, and
  destroying a record when that reads its attachments or purges its files.
  AshStorage reports that combination when the host compiles. It is a
  warning, which fails only a build with `--warnings-as-errors`; give the host
  a strategy, or the storage resources `global? true`.
- Jobs store the tenant as `Ash.ToTenant` converts it for the blob resource, so
  a struct tenant works, as long as it converts to a string or a number.
- A storage key is prefixed with the tenant, unless the attachment's `path`
  function decides the key; see [Storage keys](storage-keys.md).

## Not covered

- Field policies on the blob and attachment resources are not supported. The
  library reads `content_type`, `filename` and `metadata` as the caller, and
  for a caller a field policy refuses, they come back as `Ash.ForbiddenField`,
  with or without a `field_policy_bypass` for
  `AshStorage.Checks.AshStorageInteraction`. The attach still succeeds and the
  plain URL still works, but silently: eager analyzers stay `"pending"`, and
  on-demand variant URLs are `nil`. With `private_fields :hide` or `:include`
  on these resources, attaching, the URL calculations and purging raise.
- Who may download a file. That is decided by whoever holds its URL and by the
  serving plug, not by policies; see [Serving files](serving.md). Serving that
  looks up the blob, and could check policies on it, is proposed in
  [ash_storage#116](https://github.com/ash-project/ash_storage/issues/116).
