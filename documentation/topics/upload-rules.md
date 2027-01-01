# Upload Rules

An attachment declares which files it takes: how large they may be, and
of which content types. A file that breaks a rule is refused before it
reaches the service, and no blob row is written for it. The options are
in the [`has_one_attached`](../dsls/DSL-AshStorage.md#storage-has_one_attached)
DSL reference.

```elixir
storage do
  has_one_attached :avatar do
    max_size {5, :megabyte}
    content_types ["image/png", "image/jpeg", "image/webp"]
  end

  has_many_attached :recordings do
    max_size :infinity
  end
end
```

## `max_size`

The largest file the attachment takes:

- a positive integer, in bytes;
- `{amount, unit}`, with the unit `:byte`, `:kilobyte`, `:megabyte` or
  `:gigabyte`, in steps of 1,000: `{5, :megabyte}` is 5,000,000 bytes;
- `:infinity`, for no limit.

An attachment that declares none takes the default, 50 MB. The
configuration sets another default for every attachment that declares
none, in the same forms:

```elixir
config :ash_storage, default_max_size: {200, :megabyte}
```

It is read each time a file is checked, so `config/runtime.exs` can set
it. A value that is none of the forms raises `ArgumentError` when a file
is checked.

`AshStorage.Info.max_size/1` gives an attachment's limit in bytes, or
`:infinity`, for a form that checks the size before it sends the file:

```elixir
{:ok, attachment} = AshStorage.Info.attachment(MyApp.User, :avatar)

socket
|> allow_upload(:avatar,
  accept: ~w(.png .jpg .jpeg .webp),
  max_file_size: AshStorage.Info.max_size(attachment)
)
```

## `content_types`

The content types the attachment takes, a list of media types written
`type/subtype`. A file's type is compared after trimming, lower-casing
and dropping its parameters: `"Text/Plain; charset=utf-8"` is
`"text/plain"`. An attachment that declares none takes any type; an empty
list does not compile.

Wildcards such as `"image/*"` are not supported, and a resource that
declares one does not compile; list each type.

The type is the one the file declares, which depends on how it comes:

- `AshStorage.Operations.attach/4` and the `attach_<name>` action: the
  `:content_type` given, else `application/octet-stream`. The type of a
  `Plug.Upload` or an `Ash.Type.File` passed to them is not read: pass it
  as `:content_type`.
- A file argument with `attach_file/2`: the type of the `Ash.Type.File`,
  such as a `Plug.Upload`'s, else `application/octet-stream`.
- A stored blob attached by its signed id: the type in its row, or
  `application/octet-stream` for a row without one.

The bytes are not inspected, so a rule on
the type keeps honest clients to what the attachment takes, and does not
stop a client that declares a type its file does not have. Serve files
with the type they were stored with and `X-Content-Type-Options:
nosniff`, as the serving plugs do (see [Serving files](serving.md)).

## Where the rules are checked

| How the file comes | What is checked |
| --- | --- |
| `attach_<name>`, `AshStorage.Operations.attach/4`, a file argument with `attach_file/2` | The size and the type, before the blob row is written and before the service is called. A file with a path, such as a `Plug.Upload`, is refused by its size on disk before it is read. |
| A stored blob attached by its signed id, with `attach_blob/2` | The blob's size and type, against the rules of the attachment it comes to. |
| `AshStorage.Operations.prepare_direct_upload/3` | The declared `:byte_size` and `:content_type`, before the service is asked for a target and before the blob row is written. |
| A direct upload attached by its signed id, with `attach_blob/2` | The declared type, against the rules of the attachment it comes to, before the service is asked; then the size the service reports, against the limit. |

A direct upload sends the file from the client to the service, so the
rules are checked against what the client declares. Its `:byte_size` is
required. The refusal is an `Ash.Error.Changes.InvalidArgument` on the
option, `:byte_size` or `:content_type`, returned as
`{:error, error}`. When the upload is attached, what the service stored
is compared with what the client declared, and an upload over the limit
or that does not match is deleted, its blob left pending for the right
file; see [What the attach
compares](direct-uploads.md#what-the-attach-compares).

## Errors

A refusal is an `Ash.Error.Changes.InvalidArgument` on the argument the
file came in, or on the option of a direct upload: `:io` for `attach_<name>` and
`AshStorage.Operations.attach/4`, the file argument's name for
`attach_file/2`, and the signed id's argument for `attach_blob/2`. Forms
and the API extensions render it as an error on that field. When a file
breaks both rules, the size is reported.

| Rule | `message` | `vars` |
| --- | --- | --- |
| size | `"must be at most %{max} bytes"` | `rule: :max_size`, `max`, `byte_size` |
| type | `"must be one of the content types %{allowed}"` | `rule: :content_types`, `allowed` (the types, joined with `", "`), `content_type` |

The error holds no bytes and no filename.

```elixir
case AshStorage.Operations.attach(user, :avatar, upload,
       filename: upload.filename,
       content_type: upload.content_type
     ) do
  {:ok, result} ->
    {:ok, result}

  {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.InvalidArgument{vars: vars}]} = error} ->
    {:error, refusal(vars[:rule], vars, error)}

  {:error, error} ->
    {:error, error}
end

defp refusal(:max_size, vars, _error), do: "The file is larger than #{vars[:max]} bytes"
defp refusal(:content_types, vars, _error), do: "Use one of #{vars[:allowed]}"
defp refusal(_rule, _vars, error), do: error
```
