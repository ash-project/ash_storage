# Analyzers

Analyzers extract metadata from uploaded files — image dimensions, line counts, file hashes, etc. Results are stored on the blob's `analysis`, under each analyzer's name.

## Defining an analyzer

Implement the `AshStorage.Analyzer` behaviour:

```elixir
defmodule MyApp.ImageDimensions do
  @behaviour AshStorage.Analyzer

  @impl true
  def accept?("image/png"), do: true
  def accept?("image/jpeg"), do: true
  def accept?(_), do: false

  @impl true
  def analyze(path, _opts) do
    # path is a local file path to the uploaded content
    {:ok, %{"width" => 1920, "height" => 1080}}
  end
end
```

- `accept?/1` receives the blob's content type. Return `false` to skip analysis for that file.
- `analyze/2` receives the file path and any opts from the DSL. Return `{:ok, result_map}` or `{:error, reason}`.

## Built-in image dimensions analyzer

To extract image dimensions without maintaining image-header parsers, add the
optional [FormatParser](https://hex.pm/packages/format_parser) package to your
application's dependencies:

```elixir
{:format_parser, "~> 2.14"}
```

Then declare the analyzer on an attachment:

```elixir
has_one_attached :cover_image do
  analyzer AshStorage.Analyzers.ImageDimensions
end
```

The analyzer supports PNG, JPEG, GIF and BMP through their actual file
contents, rather than trusting their filenames. The result is a small
string-keyed map such as
`%{"format" => "png", "width" => 1920, "height" => 1080}`. Other MIME types
are skipped. The analyzer returns an error when the format is unknown or
dimensions are unavailable. It reads at most 20 MiB by default; adjust the
limit with `analyzer {AshStorage.Analyzers.ImageDimensions, max_bytes: 10 * 1024 * 1024}`.

This only extracts metadata; it does not establish that an image is safe or
valid for decoding. It does not expose the parser's raw embedded metadata
(for example, EXIF location information) in the blob's public analysis.
Applications that do not install FormatParser do not have to include it.

## Adding analyzers to attachments

Declare analyzers inside `has_one_attached` or `has_many_attached` blocks:

```elixir
storage do
  has_one_attached :cover_image do
    analyzer MyApp.ImageDimensions
    analyzer {MyApp.FileInfo, include_exif: true}
  end
end
```

The `{Module, opts}` tuple form passes `opts` as the second argument to `analyze/2`.

Every analyzer has a name, unique within its attachment. Without one, the
analyzer is named after its module's last segment, underscored: the two above
are `:image_dimensions` and `:file_info`. Give a name as the first argument,
which you must do to use one module twice in an attachment:

```elixir
has_one_attached :cover_image do
  analyzer :dimensions, MyApp.ImageDimensions
  analyzer :exif, {MyApp.FileInfo, include_exif: true}, analyze: :oban
  analyzer :info, MyApp.FileInfo
end
```

A name is a lowercase atom of letters, digits and underscores. Two analyzers
with one name in an attachment do not compile.

By default, analyzers run eagerly — synchronously during the attach operation, before the response is returned. The file data is still in memory from the upload, so no download round-trip is needed.

## Reading analyzer results

Analyzer results are stored across two blob fields:

- `blob.analysis` holds what each analyzer returned, under the analyzer's name
- `blob.ash_storage["analyzers"]` tracks the status of each analyzer, by name

`analysis` is public and read-only: no action accepts it. `ash_storage` is
private: it is the library's bookkeeping on the blob, on the blob records your
code loads, as below, but an API layer over the blob resource does not show it
and no action accepts it. The blob's `metadata` is yours: analyzers do not
write to it.

```elixir
post = Ash.load!(post, cover_image: :blob)

post.cover_image.blob.ash_storage["analyzers"]
#=> %{
#   "image_dimensions" => %{"status" => "complete"}
# }

post.cover_image.blob.analysis
#=> %{"image_dimensions" => %{"width" => 1920, "height" => 1080}}
```

A result is stored with string keys, at every depth, on every data layer. Each
analyzer's result is under its name, so two analyzers that return the same
key do not overwrite each other. A result stays until the analyzer completes
on the blob again; a later failure keeps the earlier result.

An entry holds the analyzer's status, and for a failure its reason; its
statuses are `"pending"`, `"complete"`, `"error"`, `"skipped"` (the analyzer
does not accept the blob's content type; an eager one is marked so at the
attach, a background one by its job, neither runs) and `"stale"` (below). The module
and options an analyzer runs with are not stored: they come from the
declaration.

## A blob attached more than once

Attaching a blob that already has entries, to a second record or again to
the same one, adds entries for the analyzers the blob has none for, and
leaves the others as they are: an analyzer that has completed, failed or
been skipped on the blob does not run again. To run one again, call
`AshStorage.Operations.run_analyzer/3` with its name:

```elixir
{:ok, blob} = AshStorage.Operations.run_analyzer(blob, :image_dimensions)
```

## When an analyzer fails

An analyzer that returns `{:error, reason}` gets `"status" => "error"` in its entry, and `"error"` holds the reason as text: a string as it is, any other term as `inspect/1`
shows it, cut to 500 characters. A warning is logged with the analyzer and the blob's id. When
the analyzer runs again on the blob and does not fail, its `"error"` is removed.

```elixir
post.cover_image.blob.ash_storage["analyzers"]
#=> %{
#   "image_dimensions" => %{"status" => "error", "error" => ":unsupported_format"}
# }
```

The failure is the analyzer's answer, not an error of the attach: the attach succeeds, the other
analyzers still run, and an `analyze: :oban` analyzer's job completes and is not retried. An
analyzer that raises is different: the exception fails the attach, or fails the job, which Oban
then retries.

## Using results on the host record

An analyzer's result is on the blob, in its `analysis`. AshStorage does not
copy it to the host record. Three ways to use it there, which the resources
below show together: a calculation over the blob's result, a column set in
the action that attaches the file, and a column set when a background
analyzer completes.

```elixir
defmodule MyApp.LineCount do
  @behaviour AshStorage.Analyzer

  @impl true
  def accept?(_content_type), do: true

  @impl true
  def analyze(path, _opts) do
    {:ok, %{"line_count" => path |> File.stream!() |> Enum.count()}}
  end
end
```

```elixir
defmodule MyApp.Post do
  use Ash.Resource,
    domain: MyApp.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage]

  postgres do
    table "posts"
    repo MyApp.Repo
  end

  storage do
    service :local
    blob_resource MyApp.StorageBlob
    attachment_resource MyApp.StorageAttachment

    has_one_attached :report do
      analyzer :lines, MyApp.LineCount
    end

    has_one_attached :transcript do
      analyzer :lines, MyApp.LineCount, analyze: :oban
    end
  end

  attributes do
    uuid_primary_key :id
    attribute :title, :string, allow_nil?: false, public?: true
    attribute :line_count, :integer, public?: true
  end

  calculations do
    # the report's line count, read from its blob
    calculate :report_lines,
              :integer,
              expr(type(get_path(report.blob.analysis, ["lines", "line_count"]), :integer))
  end

  actions do
    defaults [:read, create: [:title], update: [:line_count]]

    # attaches the report and copies its line count to the post
    update :set_report do
      require_atomic? false
      argument :report, :file, allow_nil?: false

      change attach_file(:report)

      change after_action(fn _changeset, post, _context ->
               blob = post.__metadata__[:report_blob]

               post
               |> Ash.Changeset.for_update(:update, %{
                 line_count: blob.analysis["lines"]["line_count"]
               })
               |> Ash.update()
             end)
    end
  end
end
```

**A calculation.** `report_lines` reads the result from the blob whenever it
is loaded. It needs no column, is always the blob's current result, and runs
in the database: a filter or a sort on it is SQL. The `type/2` cast is done in
the query, so a value that is not a number in any row fails it.

**A column set by the attaching action.** An eager analyzer has run when
`attach_file/2`'s part of the action is done, and the blob, with its result,
is in the record's metadata under `:<name>_blob`. A change declared after
`attach_file/2` reads it and updates the record, in the same transaction.

**A column set when a background analyzer completes.** The analyzer job
records each analyzer's outcome through the blob resource's
`:complete_analysis` action, whose arguments are the analyzer's name
(`analyzer`), its `status`, the `result` it returned and, for a failure, the
`error` (see `AshStorage.BlobResource`). A notifier on the blob resource sees
that action, after its write, and finds the host records through the
application's attachment rows:

```elixir
defmodule MyApp.LineCountNotifier do
  use Ash.Notifier

  require Ash.Query

  @impl true
  def notify(%Ash.Notifier.Notification{action: %{name: :complete_analysis}} = notification) do
    changeset = notification.changeset

    if Ash.Changeset.get_argument(changeset, :analyzer) == "lines" and
         Ash.Changeset.get_argument(changeset, :status) == "complete" do
      lines = Ash.Changeset.get_argument(changeset, :result)["line_count"]
      blob_id = notification.data.id

      MyApp.StorageAttachment
      |> Ash.Query.filter(blob_id == ^blob_id and name == "transcript")
      |> Ash.read!(authorize?: false)
      |> Enum.each(fn attachment ->
        MyApp.Post
        |> Ash.get!(attachment.post_id, authorize?: false)
        |> Ash.Changeset.for_update(:update, %{line_count: lines})
        |> Ash.update!(authorize?: false)
      end)
    end

    :ok
  end

  def notify(_notification), do: :ok
end
```

```elixir
defmodule MyApp.StorageBlob do
  use Ash.Resource,
    domain: MyApp.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStorage.BlobResource, AshOban],
    notifiers: [MyApp.LineCountNotifier]

  postgres do
    table "storage_blobs"
    repo MyApp.Repo
  end

  blob do
  end

  services do
    service :local, {AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}
  end

  oban do
    triggers do
      trigger :run_pending_analyzers do
        action :run_pending_analyzers
        read_action :read_blobs
        where expr(pending_analyzers == true)
        scheduler_cron "* * * * *"
        scheduler_module_name MyApp.StorageBlob.RunPendingAnalyzersScheduler
        worker_module_name MyApp.StorageBlob.RunPendingAnalyzersWorker
      end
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
    extensions: [AshStorage.AttachmentResource]

  postgres do
    table "storage_attachments"
    repo MyApp.Repo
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

A notifier runs after the analyzer's outcome is written, outside its
transaction, and at most once: if the process stops between the write and
the notifier, the column is not set. When the attach, or
`AshStorage.Operations.run_analyzer/3`, runs inside a transaction of yours,
an action's or one opened with `Ash.transact/3`, Ash holds the notification
until that transaction commits, and drops it if the transaction rolls back,
as for any action. Inside `Repo.transaction/1`, or another transaction not
opened through Ash such as `Ash.DataLayer.transaction/2`, the notification
is not sent, and Ash logs "Missed 1 notifications".

## Background analysis with AshOban

For expensive analysis (video processing, large file scanning), run analyzers in the background:

```elixir
has_one_attached :video do
  analyzer MyApp.VideoDuration, analyze: :oban
end
```

This requires AshOban to be configured on your blob resource:

```elixir
defmodule MyApp.StorageBlob do
  use Ash.Resource,
    extensions: [AshStorage.BlobResource, AshOban]

  blob do
  end

  oban do
    triggers do
      trigger :run_pending_analyzers do
        action :run_pending_analyzers
        read_action :read_blobs
        where expr(pending_analyzers == true)
        scheduler_cron("* * * * *")
        max_attempts(3)
        scheduler_module_name(MyApp.StorageBlob.RunPendingAnalyzersScheduler)
        worker_module_name(MyApp.StorageBlob.RunPendingAnalyzersWorker)
      end
    end
  end

  attributes do
    uuid_primary_key :id
  end
end
```

An attach marks the blob, and records its `analyze: :oban` analyzers as pending, when it writes the attachment row, in the same transaction: the job finds each analyzer's declaration through that row. The `where` clause ensures only blobs with pending analyzers are picked up. When the trigger fires, the `:run_pending_analyzers` action downloads the file from storage and runs each pending analyzer.

The job runs an analyzer as it is declared when the job runs, not as it was
when the file was attached. It finds the declarations through the blob's
attachment rows: those of every attachment that holds the blob. A pending
analyzer that none of them declares any more, because it was removed from the
attachment or the blob was detached, is marked `"stale"` and does not run; a
later attach that declares it makes it pending again. When two attachments
that hold one blob declare the same analyzer with different options, the
first declaration found is used and a warning is logged; declare an
analyzer the same way on every attachment that can hold the same blob, and
give different analyzers different names. A job
that runs without a tenant, such as a scheduler run over a blob resource with
attribute multitenancy, runs in the tenant of the blob's row.

The library enqueues the job on the trigger named `:run_pending_analyzers`, which must run the action of that name. `read_action :read_blobs` is optional: without it the trigger reads through the primary read, which works for the `:read` AshStorage adds and for `defaults [:read]`, but fails to compile once you declare a primary read without keyset pagination, and skips the blobs that read filters out.

A job carries the actor of the call that enqueued it only when the trigger, or
the `:ash_oban` application config, has an actor persister. Otherwise it runs
with no actor, or with the trigger's `default_actor` (AshOban 0.8.11 or later).
With policies on the blob resource, see
[Authorization and multitenancy](authorization.md) for the bypasses the jobs
need.

If you use `analyze: :oban` without this trigger configured, the host resource does not compile, and the error shows the trigger to add.

## Mixing eager and oban analyzers

You can combine both on the same attachment:

```elixir
has_one_attached :photo do
  analyzer MyApp.FileInfo                           # runs immediately
  analyzer MyApp.ImageDimensions, analyze: :oban    # runs in background
end
```

The eager analyzer runs during attach. The oban analyzer is queued and runs when Oban picks it up.
