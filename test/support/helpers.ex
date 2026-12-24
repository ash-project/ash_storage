defmodule AshStorage.Test.Helpers do
  @moduledoc false
  # Helpers for tests on `AshStorage.StorageCase`

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store

  @doc "The `signing_secret` of the test blob resources."
  def signing_secret, do: "ash-storage-test-signing-secret-0123456789"

  @doc "An `AshStorage.Service.Source` of `data`, for a service's `upload/3`."
  def source(data, opts \\ []), do: AshStorage.Service.Source.new(data, opts)

  @doc "All of `key` read through `module`'s `stream/3`, as `{:ok, binary}`."
  def read(module, key, ctx), do: AshStorage.Pipeline.Service.download(module, key, ctx)

  @doc """
  A source of `data` whose checksum is the SHA-256 of other bytes, as when
  the bytes were changed on their way to the service.
  """
  def mismatched_source(data) do
    %{source(data) | checksum: {:sha256, Base.encode64(:crypto.hash(:sha256, "other bytes"))}}
  end

  @doc """
  Fetches a URL of `AshStorage.Service.Test` whose `:base_url` is
  `http://test.local/<table>`, as the conformance suite's `:fetch`: the
  bytes from the table, and the headers the query asks for.
  """
  def fetch_test_url("http://test.local/" <> rest) do
    [path | query] = String.split(rest, "?", parts: 2)
    [table, key] = String.split(path, "/", parts: 2)
    query = URI.decode_query(List.first(query) || "")
    ctx = AshStorage.Service.Context.new(name: String.to_existing_atom(table))

    case read(Store, key, ctx) do
      {:ok, body} -> {:ok, %{status: 200, headers: test_url_headers(query), body: body}}
      {:error, %AshStorage.Error.NotFound{}} -> {:ok, %{status: 404, headers: [], body: ""}}
    end
  end

  @doc """
  Sends `body` to a target of `AshStorage.Service.Test` with
  `AshStorage.Service.Test.put_direct/2`, as the conformance suite's
  `:send`: `201` when it is stored, `400` when it is refused.
  """
  def send_test_target(target, body) do
    case Store.put_direct(target, body) do
      :ok -> {:ok, 201}
      {:error, _reason} -> {:ok, 400}
    end
  end

  @doc """
  Sends `body` to a target of `AshStorage.Service.Disk` through
  `AshStorage.Plug.DiskUpload`, mounted at the service's `:upload_url` on
  `service`, a `{AshStorage.Service.Disk, opts}` tuple, in a `Plug.Test`
  connection, as the conformance suite's `:send`: the status of the plug's
  answer.
  """
  def send_disk_target({AshStorage.Service.Disk, opts} = service, target, body) do
    upload_url = Keyword.fetch!(opts, :upload_url)
    path = String.replace_prefix(target.url, upload_url, "")

    conn =
      Enum.reduce(target.headers, Plug.Test.conn(target.method, path, body), fn {name, value},
                                                                                conn ->
        Plug.Conn.put_req_header(conn, name, value)
      end)

    conn =
      AshStorage.Plug.DiskUpload.call(conn, AshStorage.Plug.DiskUpload.init(service: service))

    {:ok, conn.status}
  end

  @doc "The Disk service of `AshStorage.Service.DiskConformanceTest`, which takes direct uploads."
  def disk_conformance_service do
    root = Path.join(System.tmp_dir!(), "ash_storage_disk_conformance")

    {AshStorage.Service.Disk,
     root: root,
     base_url: "/files",
     upload_url: "/uploads",
     url_secret: "ash-storage-disk-conformance-secret-0123",
     upload_secret: "ash-storage-disk-conformance-upload-secret"}
  end

  defp test_url_headers(%{"disposition" => disposition} = query) do
    disposition = String.to_existing_atom(disposition)

    [
      {"content-disposition",
       AshStorage.Plug.ResponseMetadata.content_disposition(disposition, query["filename"])}
      | if(query["content_type"], do: [{"content-type", query["content_type"]}], else: [])
    ]
  end

  defp test_url_headers(_query), do: []

  @doc """
  The URL `module.url/3` gives for `key`, with `options` (keyword) as its
  `AshStorage.Service.UrlOptions`; fails the test on an error.
  """
  def url!(module, key, ctx, options \\ []) do
    {:ok, url} = module.url(key, ctx, struct!(AshStorage.Service.UrlOptions, options))
    url
  end

  @doc "A path named `name` in the test's temporary directory."
  def tmp_path(name), do: Path.join(Process.get(:ash_storage_tmp_dir), name)

  @doc "A `%Plug.Upload{}` of a new file with `content`."
  def plug_upload(content, filename, content_type \\ "text/plain") do
    path = tmp_path("upload-#{System.unique_integer([:positive])}")
    File.write!(path, content)
    %Plug.Upload{path: path, filename: filename, content_type: content_type}
  end

  @doc """
  Prepares a direct upload of `content` for `resource`'s attachment `name`
  and puts the file in the test service, as a client would, and returns the
  blob. Options: `:filename` (default `"<name>.txt"`), `:content_type`
  (default `"text/plain"`); the rest go to `prepare_direct_upload/3`.
  """
  def direct_upload!(resource, name, content, opts \\ []) do
    {filename, opts} = Keyword.pop(opts, :filename, "#{name}.txt")
    {content_type, opts} = Keyword.pop(opts, :content_type, "text/plain")

    {:ok, upload} =
      Operations.prepare_direct_upload(
        resource,
        name,
        [filename: filename, content_type: content_type, byte_size: byte_size(content)] ++ opts
      )

    :ok = Store.put_direct(upload, content)
    prepared_blob!(upload, AshStorage.Info.storage_blob_resource!(resource), opts)
  end

  @doc """
  The blob of a prepared direct upload: verifies its signed id with the test
  secret and reads the blob its `b` claim names, in the tenant of `opts`.
  """
  def prepared_blob!(%AshStorage.DirectUpload{signed_blob_id: id}, blob_resource, opts \\ []) do
    {:ok, %{"b" => key}} = AshStorage.Token.verify(id, signing_secret(), purpose: :attach_blob)

    Ash.get!(
      blob_resource,
      key,
      [action: :read_blobs, authorize?: false] ++ Keyword.take(opts, [:tenant])
    )
  end

  @doc """
  A signed blob id for `blob`, for `resource`'s attachment `name`, from
  `Operations.sign_blob_id/4` with `opts`.
  """
  def signed_id(blob, resource, name, opts \\ []) do
    {:ok, signed_id} = Operations.sign_blob_id(blob, resource, name, opts)
    signed_id
  end

  @doc "Runs `record`'s `update_<name>_blob` action with a signed id for `blob`."
  def update_with_blob(record, name, blob, opts \\ []) do
    id = signed_id(blob, record.__struct__, name, Keyword.take(opts, [:tenant]))

    record
    |> Ash.Changeset.for_update(:"update_#{name}_blob", %{:"#{name}_blob_id" => id}, opts)
    |> Ash.update()
  end

  @doc "The Oban worker of `resource`'s `trigger`."
  def worker(resource, trigger), do: AshOban.Info.oban_trigger(resource, trigger).worker

  @doc "Runs the jobs queued for `resource`'s `trigger`, and returns the counts."
  def drain(resource, trigger, opts \\ []) do
    queue = AshOban.Info.oban_trigger(resource, trigger).queue
    Oban.drain_queue([queue: queue] ++ opts)
  end

  @doc """
  Analyzer entries in the pending state, as an attach records them for
  `analyze: :oban` analyzers: one per name, or per `{name, extra}`,
  whose `extra` is merged into the entry.
  """
  def pending_analyzers(analyzers) do
    Map.new(analyzers, fn
      {name, extra} -> {to_string(name), Map.merge(pending_entry(), extra)}
      name -> {to_string(name), pending_entry()}
    end)
  end

  defp pending_entry, do: %{"status" => "pending"}

  @doc """
  Seeds an attachment row that ties `blob` to `record` under the attachment
  `name`, without running anything an attach runs. A background analyzer
  finds its declaration through such a row.
  """
  def link!(blob, %resource{} = record, name, opts \\ []) do
    {:ok, target} = AshStorage.Pipeline.resolve(resource, name)

    params =
      target
      |> AshStorage.Pipeline.Owner.keys(record)
      |> Map.new()
      |> Map.put(:blob_id, AshStorage.Pipeline.BlobKey.value(blob))

    Ash.Seed.seed!(target.attachment_resource, params, opts)
  end

  @doc "Replaces `blob`'s analyzer entries, keyed by name."
  def put_analyzers!(blob, analyzers) do
    state = AshStorage.Pipeline.State.read(blob)
    Ash.Seed.update!(blob, %{ash_storage: Map.put(state, "analyzers", analyzers)})
  end

  @doc """
  Deletes, on `repo` and outside the sandbox, the variant rows of the blob
  with id `blob_id` and the jobs enqueued for them, so that a test that
  committed them can delete the blob.
  """
  def delete_variant_rows!(repo, blob_id) do
    id = Ecto.UUID.dump!(blob_id)

    repo.query!(
      "DELETE FROM oban_jobs WHERE args -> 'primary_key' ->> 'id' IN " <>
        "(SELECT id::text FROM storage_blobs WHERE variant_of_blob_id = $1)",
      [id]
    )

    repo.query!("DELETE FROM storage_blobs WHERE variant_of_blob_id = $1", [id])
  end

  @doc """
  Deletes, on `repo` and outside the sandbox, the committed jobs of blob
  rows that no longer exist, such as those of the variant rows that a purge
  removed with their source while a test ran.
  """
  def delete_jobs_of_missing_blobs!(repo) do
    repo.query!(
      "DELETE FROM oban_jobs WHERE worker LIKE 'AshStorage.%Blob.%' AND NOT EXISTS " <>
        "(SELECT 1 FROM storage_blobs WHERE id::text = oban_jobs.args -> 'primary_key' ->> 'id')"
    )
  end
end
