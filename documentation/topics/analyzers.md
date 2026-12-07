# Analyzers

Analyzers extract metadata from uploaded files — image dimensions, line counts, file hashes, etc. Results are stored on the blob's `analyzers` map and can optionally be written back to attributes on the parent record.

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
- `analyze/2` receives the file path and any opts from the DSL. Return `{:ok, metadata_map}` or `{:error, reason}`.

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

By default, analyzers run eagerly — synchronously during the attach operation, before the response is returned. The file data is still in memory from the upload, so no download round-trip is needed.

## Reading analyzer results

Analyzer results are stored across two blob fields:

- `blob.analyzers` tracks the status of each analyzer
- `blob.metadata` holds the merged result data from all analyzers

`metadata` is public. `analyzers` is private: it is on the blob records your
code loads, as below, but an API layer over the blob resource does not show it
and no action accepts it. To expose the status on purpose, add a calculation to
the blob resource:

```elixir
calculations do
  calculate :analysis, :map, expr(analyzers), public?: true
end
```

```elixir
post = Ash.load!(post, cover_image: :blob)

post.cover_image.blob.analyzers
#=> %{
#   "MyApp.ImageDimensions" => %{"status" => "complete", "opts" => %{}}
# }

post.cover_image.blob.metadata
#=> %{"width" => 1920, "height" => 1080}
```

If multiple analyzers return overlapping keys, later results overwrite earlier ones in the metadata map.

## When an analyzer fails

An analyzer that returns `{:error, reason}` gets `"status" => "error"` in the blob's `analyzers`
map, and `"error"` holds the reason as text: a string as it is, any other term as `inspect/1`
shows it, cut to 500 characters. A warning is logged with the analyzer and the blob's id. When
the analyzer runs again on the blob and does not fail, its `"error"` is removed.

```elixir
post.cover_image.blob.analyzers
#=> %{
#   "MyApp.ImageDimensions" => %{"status" => "error", "error" => ":unsupported_format", "opts" => %{}}
# }
```

The failure is the analyzer's answer, not an error of the attach: the attach succeeds, the other
analyzers still run, and an `analyze: :oban` analyzer's job completes and is not retried. An
analyzer that raises is different: the exception fails the attach, or fails the job, which Oban
then retries.

## Writing results to parent attributes

Use `write_attributes` to map analyzer result keys to attributes on the parent record:

```elixir
storage do
  has_one_attached :cover_image do
    analyzer MyApp.ImageDimensions,
      write_attributes: [width: :image_width, height: :image_height]
  end
end

attributes do
  attribute :image_width, :integer, public?: true
  attribute :image_height, :integer, public?: true
end
```

When `ImageDimensions` returns `%{"width" => 1920, "height" => 1080}`, the values are written to `:image_width` and `:image_height` on the parent record as part of the same action — no extra update query.

For eager analyzers, this happens before the action's transaction, once the
file is uploaded, via `force_change_attributes`.

For oban analyzers, the job writes the values through an update action that
AshStorage generates on the parent resource, `:write_analyzer_attributes`. It
exists when an analyzer on the resource declares `write_attributes`, accepts no
input, and sets only the attributes those analyzers name. It is not public
(`public?: false`), so API extensions do not expose it, and it is not meant to
be called by the application. The resource's
`:update` action is not involved, so its changes and validations do not run.
The changes and validations in the resource's `changes` and `validations`
blocks that apply to updates do run, and see the analyzer's values.

The job reads and updates the parent record with the job's actor, which is `nil`
unless the trigger restores one, in the tenant the attach was made in. A parent
resource with policies has to allow that read and that update, for example
with the `AshStorage.Checks.AshStorageInteraction` bypass (see
[Authorization and multitenancy](authorization.md)):

```elixir
policies do
  bypass AshStorage.Checks.AshStorageInteraction do
    authorize_if always()
  end

  # the application's policies
end
```

The outcome of the write is on the analyzer's entry, next to its status:

- written: no `"write_error"`, and one an earlier run left is removed;
- the parent record is not found, or the job cannot read it: no
  `"write_error"`, and a warning is logged;
- the write fails before the parent's update opens its transaction, because a
  policy refuses it, the changeset is invalid (a validation that runs before
  the transaction fails, for example), or the entry is stale: it names a
  resource that no longer exists, a resource without the action, or an
  attribute no analyzer declares; or the write raises. The reason is kept as
  text in `"write_error"`, and a warning is logged. When the result has a value
  for an attribute no analyzer declares, none of the attributes are written.

In these three cases the analysis itself has succeeded: the entry's status is
`"complete"` and the result is in the blob's metadata. After a raise in an
`after_action` hook of the parent's update, the attributes may have been
written although an error is recorded.

A write that fails inside the parent update's transaction, on a data layer with
transactions, is not recorded: for example a `before_action` or
`after_action` hook that returns an error, a validation declared with
`before_action?: true`, or a database constraint such as `NOT NULL`. The job
runs the analyzer in a transaction, and the failure rolls all of it back, the
analyzer's outcome included. The job fails, as it did before the write-back
had its dedicated action, and is retried as far as the trigger's
`max_attempts` allows; the entry stays `"pending"` until a run succeeds.

```elixir
blob.analyzers
#=> %{
#   "MyApp.ImageDimensions" => %{
#     "status" => "complete",
#     "write_error" => "...",
#     "opts" => %{},
#     ...
#   }
# }
```

An application action named `:write_analyzer_attributes` on a resource whose
analyzers write attributes is refused when the resource compiles.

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

The `where` clause ensures only blobs with pending analyzers are picked up. When the trigger fires, the `:run_pending_analyzers` action downloads the file from storage and runs each pending analyzer. The library enqueues the job on the trigger named `:run_pending_analyzers`, which must run the action of that name. `read_action :read_blobs` is optional: without it the trigger reads through the primary read, which works for the `:read` AshStorage adds and for `defaults [:read]`, but fails to compile once you declare a primary read without keyset pagination, and skips the blobs that read filters out.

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
