# Services

A storage service is where the files of a blob resource live: a folder on
disk, an S3 bucket, an Azure container. This guide covers declaring
services and naming them, configuring them, taking options from the
tenant, keeping several copies with a Mirror, and writing a service.

## Declaring services and naming them

A blob resource declares its services in its
[`services`](../dsls/DSL-AshStorage.BlobResource.md#services) section, each
under a name. A definition is a `{module, options}` tuple; it can be
given there, or left to the configuration:

```elixir
defmodule MyApp.Storage.Blob do
  use Ash.Resource,
    otp_app: :my_app,
    domain: MyApp.Storage,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage.BlobResource]

  services do
    service :local, {AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}
    service :primary
  end

  attributes do
    uuid_primary_key :id
  end

  # ...
end
```

A host names one of them in its `storage` section, with `service
:primary`, and an attachment can name another with the `service` option
of its declaration. A blob's row stores the name of the service its file
is in, and every operation on the blob resolves that name again: an
upload, a read, a URL, a purge that starts from the row.

## Configuration

A name without a definition in the `services` section is defined in the
application's configuration, under the blob resource's `otp_app`. A
definition there replaces the one in the section whole:

```elixir
config :my_app, MyApp.Storage.Blob,
  services: [
    primary: {AshStorage.Service.S3, bucket: "acme", region: "eu-west-1"}
  ]
```

The configuration is read on each call, so a value set in
`config/runtime.exs` is the one used. Check the definitions when the
application starts, so that a missing or wrong one fails the boot instead
of the first upload:

```elixir
defmodule MyApp.Application do
  use Application

  @impl true
  def start(_type, _args) do
    AshStorage.Services.validate!(MyApp.Storage.Blob)

    Supervisor.start_link([], strategy: :one_for_one, name: MyApp.Supervisor)
  end
end
```

`AshStorage.Services.validate!/1` raises for a declared name without a
definition, a module that is not a service, a capability it does not
know, a Mirror whose children are wrong, options that only a Mirror reads,
a configuration key the blob resource does not declare, and whatever a
service's `validate_options/2` reports. The compiler checks the services
defined in the `services` section, and prints a warning.

## A name keeps reaching its files

A blob's row holds the name, not the options, so the definition under a
name must keep reaching the files stored under it for as long as they
exist. Changing a bucket's credentials or endpoint is fine; pointing the
name at another bucket strands every file stored before. To put new files
elsewhere, declare a new name, name it on the host, and keep the old name
declared until its blobs are gone or moved.

Do not give two names the same place, such as one bucket with the same
prefix. A key is unique per name, so two blobs could be given one file,
and purging one would remove the other's. For Disk services of one blob
resource this is checked: a root that is the root of another, or lies
inside it, is reported when the resource compiles and by
`AshStorage.Services.validate!/1`. The paths are compared, not the
directories, so a symbolic link to the same place is not noticed; nor is
a root that comes from the tenant, or one of another blob resource.

## Options from the tenant

A definition's options can come in part from a function of the tenant,
under the reserved key `:tenant_opts`. The function receives the tenant
and returns a keyword list, which is merged over the fixed options:

```elixir
defmodule MyApp.Storage.TenantBlob do
  use Ash.Resource,
    otp_app: :my_app,
    domain: MyApp.Storage,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage.BlobResource]

  multitenancy do
    strategy :context
  end

  services do
    service :primary,
            {AshStorage.Service.S3,
             region: "eu-west-1", tenant_opts: &MyApp.Storage.TenantOptions.s3/1}
  end

  attributes do
    uuid_primary_key :id
  end

  # ...
end

defmodule MyApp.Storage.TenantOptions do
  def s3(tenant), do: [bucket: "acme-#{tenant}"]
end
```

In the configuration, write the function as `{module, function,
extra_args}`, which a release can write to its configuration file. Its
limits:

- the blob resource must be multitenant, so that a purge that starts from
  a row knows the tenant;
- a call without a tenant fails with `AshStorage.Error.Invalid` and the
  reason `:tenant_required`;
- the function is called on every resolution, so it must be cheap and
  must not raise;
- it must give the same answer for a tenant for as long as files are
  stored under the name, as any definition must;
- `AshStorage.Plug.DiskUpload` cannot take uploads for a name with
  `:tenant_opts`: a request has a key and no tenant.

See "Options from the tenant" in `AshStorage.Services`.

## Mirror

`AshStorage.Service.Mirror` keeps each file in several services of the
same blob resource. It names its children:

```elixir
defmodule MyApp.Storage.MirroredBlob do
  use Ash.Resource,
    otp_app: :my_app,
    domain: MyApp.Storage,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage.BlobResource]

  services do
    service :primary, {AshStorage.Service.S3, bucket: "primary"}
    service :backup, {AshStorage.Service.S3, bucket: "backup", region: "eu-west-1"}
    service :durable, {AshStorage.Service.Mirror, primary: :primary, mirrors: [:backup]}
  end

  attributes do
    uuid_primary_key :id
  end

  # ...
end
```

An upload goes to the primary, then to each mirror; a read goes to the
primary and falls through to the next child when the file is not there;
a delete goes to every child. A Mirror grants what every child grants,
and URLs from the primary.

A Mirror takes no direct uploads. A direct upload goes from the client to
one service; to a Mirror it would reach one child, and nothing would copy
it to the others. Upload a mirrored attachment through the application,
with `AshStorage.Operations.attach/4` or an `attach_file/2` change, which
writes to every child; an attachment that takes direct uploads names
another service. See `AshStorage.Service.Mirror`.

## What the bundled services grant

Every bundled service grants `:logical_checksum`, a Mirror when every
child does. The other capabilities depend on the
service and its options:

| Service | `:direct_upload` | `:range` | `:url` | `:url_disposition` |
|---|---|---|---|---|
| `AshStorage.Service.Disk` | with `:upload_url` and `:upload_secret` | yes | with `:base_url` | with `:base_url` and `:url_secret` |
| `AshStorage.Service.S3` | yes | yes | yes | with `presigned: true` |
| `AshStorage.Service.AzureBlob` | unless a SAS token is configured | yes | yes | with `presigned: true`, unless a SAS token is configured |
| `AshStorage.Service.Mirror` | no | when every child does | as its primary | as its primary |
| `AshStorage.Service.Test` | yes | yes | yes | yes |

A URL that expires lives the service's `:expires_in`, or the `expires_in`
of the `AshStorage.Service.UrlOptions` when that is shorter: S3 and
AzureBlob with `presigned: true`, and Disk with `:url_secret`. A Mirror passes
the options to its primary, and its errors back. Without those options
the URL does not expire. A URL from AzureBlob with a configured SAS token
expires when the token does, so asked for one with an `expires_in`, it
returns `AshStorage.Error.Unsupported` with the reason
`:expires_in_with_sas_token` and no URL.

Disk, S3 and AzureBlob read a file as the stream is consumed, a chunk at
a time. S3 reads a range with its `Range` header and AzureBlob with
`x-ms-range`. A stream from S3 or AzureBlob can be read once, and is
closed when no chunk is taken for 60 seconds; a read after either raises
`AshStorage.Error.Unavailable` with the reason `:closed`.

S3 and AzureBlob read on a pool of connections apart from their other
requests: a read, whole or streamed, holds one until it ends, so
`:read_pool_size` (50 by default) reads of an endpoint can be open at
once. A read that finds no connection free within `:read_pool_timeout`
milliseconds (5000 by default) is `AshStorage.Error.Unavailable` with the
reason `:pool_timeout`; uploads, `head/2` and deletes do not wait for
reads.

This was run with Req 0.7.5 and Finch 0.25.0 against RustFS and Azurite
over plain HTTP, not against AWS or Azure.

## Writing a service

A service is a module that `use`s `AshStorage.Service` and implements its
callbacks. Write `use`, not `@behaviour AshStorage.Service`: `use` is what
1.x supports, and a later 1.x version may give a new optional callback its
default through it. This one keeps files in a folder:

```elixir
defmodule MyApp.Storage.FolderService do
  use AshStorage.Service

  alias AshStorage.Error
  alias AshStorage.Service.Source

  @impl true
  def capabilities(_ctx), do: [:logical_checksum, :range]

  @impl true
  def upload(key, %Source{} = source, ctx) do
    data = Source.binary(source)
    {:sha256, expected} = Source.checksum(source, :sha256)
    actual = sha256(data)

    with {:ok, path} <- path(key, ctx, :upload) do
      cond do
        actual != expected ->
          {:error,
           %Error.ChecksumMismatch{
             service: ctx.service,
             operation: :upload,
             key: key,
             algorithm: :sha256,
             expected: expected,
             actual: actual
           }}

        :ok == File.mkdir_p(Path.dirname(path)) and :ok == File.write(path, data) ->
          {:ok, %{}}

        true ->
          {:error, %Error.Unavailable{service: ctx.service, operation: :upload, key: key}}
      end
    end
  end

  @impl true
  def stream(key, ctx, opts) do
    with {:ok, path} <- path(key, ctx, :stream),
         {:ok, data} <- read(path, key, ctx, :stream) do
      {:ok, [slice(data, Keyword.get(opts, :range))]}
    end
  end

  @impl true
  def head(key, ctx) do
    with {:ok, path} <- path(key, ctx, :head),
         {:ok, data} <- read(path, key, ctx, :head) do
      {:ok, %{byte_size: byte_size(data), checksum: {:sha256, sha256(data)}, content_type: nil}}
    end
  end

  @impl true
  def delete(key, ctx) do
    with {:ok, path} <- path(key, ctx, :delete) do
      case File.rm(path) do
        result when result in [:ok, {:error, :enoent}] ->
          :ok

        {:error, _} ->
          {:error, %Error.Unavailable{service: ctx.service, operation: :delete, key: key}}
      end
    end
  end

  # A key is not trusted: one that leaves the root is refused
  defp path(key, ctx, operation) do
    case Path.safe_relative(key) do
      {:ok, relative} -> {:ok, Path.join(Keyword.fetch!(ctx.service_opts, :root), relative)}
      :error -> {:error, %Error.Invalid{service: ctx.service, operation: operation, key: key}}
    end
  end

  defp read(path, key, ctx, operation) do
    case File.read(path) do
      {:ok, data} ->
        {:ok, data}

      {:error, _} ->
        {:error, %Error.NotFound{service: ctx.service, operation: operation, key: key}}
    end
  end

  defp slice(data, nil), do: data
  defp slice(data, {first, _last}) when first >= byte_size(data), do: ""
  defp slice(data, {first, nil}), do: binary_part(data, first, byte_size(data) - first)

  defp slice(data, {first, last}),
    do: binary_part(data, first, min(last, byte_size(data) - 1) - first + 1)

  defp sha256(data), do: :sha256 |> :crypto.hash(data) |> Base.encode64()
end
```

It is declared as any other: `service :files, {MyApp.Storage.FolderService,
root: "/var/files"}`.

### The callbacks

- `capabilities/1` lists what may be done with the service as its context
  configures it. Ask for what it lists and nothing else: `:url` needs
  `url/3`, `:direct_upload` needs `direct_upload/3`. See "Capabilities" in
  `AshStorage.Service`.
- `upload/3` stores an `AshStorage.Service.Source` under a key and returns
  `{:ok, %{}}`, or `{:ok, %{state: map}}` for what the service must
  remember about the file.
- `stream/3` returns `{:ok, enumerable}` of binaries, with the bytes of
  `range: {first, last}` when it grants `:range`.
- `head/2` reports the size, a checksum of the bytes as `{:sha256,
  base64}` or `{:md5, base64}` or `nil`, and a content type or `nil`.
  The size is the number of bytes `stream/3` yields for the key: the
  attach of a direct upload compares it, the content type and the
  checksum with what was declared, and refuses an upload whose size the
  service cannot tell.
- `delete/2` returns `:ok`, also for a key that holds no file.
- `url/3` and `direct_upload/3`, when the service grants `:url` and
  `:direct_upload`. A service whose URLs expire either gives a URL that
  lives no longer than the `expires_in` of the
  `AshStorage.Service.UrlOptions`, when it is given, or returns an error
  and no URL: `AshStorage.Plug.Blobs` passes it when it redirects, so that
  the URL does not outlive the application's. A service whose URLs never
  expire ignores it.
- `validate_options/2`, optional, checks the options the service is defined
  with, when the resource compiles and when the application calls
  `AshStorage.Services.validate!/1`. It gets the context and the
  definitions of all services of the blob resource, and returns `:ok` or
  `{:error, message}`, one message or a list. A message goes on after the
  service's name: `{:error, "needs a :root"}` is reported as
  `MyApp.Storage.Blob: :files needs a :root`. Put no option value in it.

### Errors

Every error is `{:error, exception}` with one of the exceptions of
`AshStorage.Error`: `NotFound` for a key without a file, `Denied` for
refused credentials, `Unavailable` when the service failed or could not be
reached, `Invalid` for a request that cannot succeed, `ChecksumMismatch`
for bytes that do not match their checksum. Fill in `:service`,
`:operation` and `:key`, and never put a response body or an option value
in an error.

### State

What `upload/3` returns under `:state`, a map with string keys and JSON
values, is stored on the blob's row and handed back in `ctx.state` to
every later call for that file. Keep it to what the service cannot find
again from the key, such as a version id. A service that wraps another
one, as below, hands the inner service its state.

A key that holds no file is `NotFound` also when `ctx.state` is `nil`,
which is how the conformance suite asks for a missing key. A service that
needs its state to read looks for the file before it looks at the state;
a wrapper asks its inner service first.

### The source and checksums

The source carries the bytes, their size, and their SHA-256 as `{:sha256,
base64}`. A service checks the bytes against the checksum on their way
in, as the example does, and refuses them with `ChecksumMismatch`, storing
nothing, when they differ. `AshStorage.Service.Source.checksum/2` gives
the MD5 too, for a provider that verifies an MD5. A service that grants
`:logical_checksum` lets the blob's row keep the checksum of the bytes the
caller gave, which the library compares when the file is read back; a
service that changes the bytes it stores grants it only if it gives back
the bytes it was given.

### Wrapping another service

A service can store through another one. This one encrypts each file
with a separate key, and stores the result in the service its `:inner`
option names, declared beside it. It keeps the file's key in the blob's
state, wrapped by the key its `:key_id` option names.

The example shows how a wrapping service is built, not how to encrypt: it
is not for production. `MyApp.Cipher` stands for an encryption library
you have reviewed, with keys kept outside the database, for example in a
key management service.

```elixir
defmodule MyApp.Storage.EncryptedBlob do
  use Ash.Resource,
    otp_app: :my_app,
    domain: MyApp.Storage,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage.BlobResource]

  services do
    service :files, {MyApp.Storage.FolderService, root: "priv/encrypted"}
    service :encrypted, {MyApp.Storage.EncryptedService, inner: :files, key_id: "2026-12"}
  end

  attributes do
    uuid_primary_key :id
  end

  # ...
end
```

It resolves the name with `AshStorage.Services.child/2`, as a Mirror
resolves its children, so the inner service is the one the configuration
gives. It returns the file's wrapped key and the id of the key that
wraps it as its state, with the inner service's state under `"inner"`,
and hands that entry back to the inner service on each call. It asks the
inner service first, so that a missing file is `NotFound` with or without
a state:

```elixir
defmodule MyApp.Storage.EncryptedService do
  use AshStorage.Service

  alias AshStorage.Error
  alias AshStorage.Service.Source
  alias AshStorage.Services

  # The inner service is another one the blob resource declares
  @impl true
  def validate_options(ctx, definitions) do
    inner = ctx.service_opts[:inner]

    if inner != ctx.service and is_map_key(definitions, inner),
      do: :ok,
      else: {:error, "needs `:inner` with the name of another service the blob resource declares"}
  end

  # No :range or :url: the inner service holds ciphertext
  @impl true
  def capabilities(ctx) do
    case inner(ctx) do
      {:ok, _} -> [:logical_checksum]
      {:error, _} -> []
    end
  end

  @impl true
  def upload(key, %Source{} = source, ctx) do
    plaintext = Source.binary(source)
    {:sha256, expected} = Source.checksum(source, :sha256)
    actual = :sha256 |> :crypto.hash(plaintext) |> Base.encode64()

    file_key = MyApp.Cipher.generate_key()
    key_id = Keyword.fetch!(ctx.service_opts, :key_id)

    state = %{
      "key_id" => key_id,
      "file_key" => Base.encode64(MyApp.Cipher.wrap_key(file_key, key_id))
    }

    # The inner service checks the ciphertext; this checks what the caller gave
    with :ok <- verify(key, ctx, expected, actual),
         {:ok, {inner, inner_ctx}} <- inner(ctx),
         ciphertext = MyApp.Cipher.encrypt(plaintext, file_key),
         {:ok, result} <- inner.upload(key, Source.new(ciphertext), inner_ctx) do
      case result do
        %{state: inner_state} when inner_state != nil ->
          {:ok, %{state: Map.put(state, "inner", inner_state)}}

        _ ->
          {:ok, %{state: state}}
      end
    end
  end

  @impl true
  def stream(key, ctx, _opts) do
    with {:ok, {inner, inner_ctx}} <- inner(ctx),
         {:ok, chunks} <- inner.stream(key, inner_ctx, []),
         {:ok, file_key} <- file_key(key, ctx) do
      {:ok, [chunks |> Enum.join() |> MyApp.Cipher.decrypt(file_key)]}
    end
  end

  # The inner checksum is of the ciphertext, so none is reported
  @impl true
  def head(key, ctx) do
    with {:ok, {inner, inner_ctx}} <- inner(ctx),
         {:ok, head} <- inner.head(key, inner_ctx) do
      {:ok, %{head | byte_size: MyApp.Cipher.plaintext_size(head.byte_size), checksum: nil}}
    end
  end

  @impl true
  def delete(key, ctx) do
    with {:ok, {inner, inner_ctx}} <- inner(ctx), do: inner.delete(key, inner_ctx)
  end

  defp verify(_key, _ctx, checksum, checksum), do: :ok

  defp verify(key, ctx, expected, actual) do
    {:error,
     %Error.ChecksumMismatch{
       service: ctx.service,
       operation: :upload,
       key: key,
       algorithm: :sha256,
       expected: expected,
       actual: actual
     }}
  end

  @doc "The state with the file's key wrapped by the key `key_id` names."
  def rewrap(nil, _key_id), do: nil

  def rewrap(%{"key_id" => old_id, "file_key" => wrapped} = state, key_id) do
    file_key = MyApp.Cipher.unwrap_key(Base.decode64!(wrapped), old_id)
    wrapped = Base.encode64(MyApp.Cipher.wrap_key(file_key, key_id))
    %{state | "key_id" => key_id, "file_key" => wrapped}
  end

  # Without the state the file cannot be read
  defp file_key(key, ctx) do
    case ctx.state do
      %{"key_id" => key_id, "file_key" => wrapped} ->
        {:ok, MyApp.Cipher.unwrap_key(Base.decode64!(wrapped), key_id)}

      _ ->
        {:error,
         %Error.Invalid{service: ctx.service, operation: :stream, key: key, reason: :no_key}}
    end
  end

  # The service :inner names, with its entry of this service's state
  defp inner(ctx) do
    with {:ok, {module, inner_ctx}} <-
           Services.child(ctx, Keyword.fetch!(ctx.service_opts, :inner)) do
      {:ok, {module, %{inner_ctx | state: Map.get(ctx.state || %{}, "inner")}}}
    end
  end
end
```

To retire the key that wraps the files' keys, in this order:

1. Give new files the new key: set `:key_id` to it in the configuration,
   on every node.
2. Rewrite the state of every blob of the service with
   `AshStorage.BlobState.update_service/3` while the old key can still
   unwrap it, here with the example's `rewrap/2`:
   `AshStorage.BlobState.update_service(blob, &MyApp.Storage.EncryptedService.rewrap(&1, "2027-06"))`.
   Each blob has a separate state, and each variant is a blob, so this
   covers every blob of the service, variants included. A variant that is
   not generated yet has no state, and `rewrap/2` leaves it so.
3. Check that no blob's state names the old key: an upload or a variant
   that began before the first step can still have stored a file under
   it.
4. Only then retire the old key. A file whose key it still wraps cannot
   be read without it.

Under a Mirror, or under another wrapper, the wrapper's state is an entry
of the outer service's state, and the function finds it there.

`AshStorage.Services.child/2` refuses a name that leads back to the
service asking for it, with `AshStorage.Error.Invalid` and the reason
`{:service_cycle, name}`, so services that name each other fail instead
of calling each other without end. Neither the compiler nor
`AshStorage.Services.validate!/1` knows which names a wrapper calls, so
the example checks the name in `validate_options/2`. A name that leads
back to the wrapper through another service still shows at its first use:
run the conformance suite under the wrapper's name, as below.
`capabilities/1` of a wrapper answers `[]` when its inner service cannot
be resolved, as the example does.

## Testing a service

`AshStorage.Service.Conformance` checks a service against the rules
above. Each check needs the capability it tests, and passes without
running when the service does not grant it:

```elixir
defmodule MyApp.Storage.FolderServiceTest do
  use AshStorage.Service.Conformance,
    tags: [:tmp_dir],
    service: fn %{tmp_dir: root} -> {MyApp.Storage.FolderService, root: root} end
end
```

`service:` can be a function, called in each test; a function of one
argument receives the test's context, for a root or a bucket that `setup`
makes. A service that resolves others by name is tested under its name on
the blob resource that declares it:

```elixir
defmodule MyApp.Storage.EncryptedServiceTest do
  use AshStorage.Service.Conformance,
    tags: [:tmp_dir],
    blob_resource: MyApp.Storage.EncryptedBlob,
    name: :encrypted,
    service: fn %{tmp_dir: root} ->
      # The inner service is resolved by name: configure it to the test's folder
      Application.put_env(:my_app, MyApp.Storage.EncryptedBlob,
        services: [files: {MyApp.Storage.FolderService, root: root}]
      )

      {MyApp.Storage.EncryptedService, inner: :files, key_id: "test"}
    end
end
```

Give `fetch:` a function that fetches a URL, and the suite compares the
bytes behind the URLs the service gives. A service that cannot check the
bytes against their checksum on their way in leaves that check out with
`verifies_in_transit: false`.

For a service that takes direct uploads, give `send:` a function that
sends a body to an `AshStorage.DirectUpload.Target` as a client would and
returns `{:ok, status}`, and `binds:` the list of what its targets hold a
client to, of `:byte_size`, `:content_type` and `:checksum`. The suite
then sends the declared bytes to a target and expects them stored, with
no `:mismatch` in what `head/2` reports, and
for each entry of `binds:` sends a target what it does not take and
expects a refusal, with nothing stored. Without `send:` it looks at the
targets' shape only. The library's tests give the Test service and an
S3 target by `PUT` all three, an S3 form by `POST` the size and the type,
a Disk target, sent through `AshStorage.Plug.DiskUpload`, the size and the
checksum, and an Azure target none, since its SAS binds neither the size nor the
type; S3 was run against RustFS and Azure against Azurite. See
`AshStorage.Service.Conformance`.

## Reserved

Two capabilities are reserved, with the shapes their callbacks will have,
so that a service does not use the names for something else:

- `:copy`, with `copy(source_key, destination_key, ctx)` returning `:ok` or
  `{:error, error}`, a copy inside one service;
- `:list`, with `list(prefix, ctx, opts)` returning `{:ok, enumerable}` of
  `%{key: key, byte_size: size, last_modified: datetime}`, lazily, or
  `{:error, error}`.

Neither is a callback yet. A service that `use`s `AshStorage.Service`
gets them as optional callbacks without a change when they arrive.
