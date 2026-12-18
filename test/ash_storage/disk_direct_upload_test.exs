defmodule AshStorage.DiskDirectUploadTest do
  # A direct upload to a Disk service: prepared, sent through
  # `AshStorage.Plug.DiskUpload`, and attached
  use AshStorage.StorageCase, async: false

  import Plug.Test
  import AshStorage.Test.Helpers, only: [prepared_blob!: 2]

  alias AshStorage.Operations

  @root Path.join(System.tmp_dir!(), "ash_storage_disk_direct_upload_test")

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.DiskDirectUploadTest.Host,
      services: [
        local:
          {AshStorage.Service.Disk,
           root: Path.join(System.tmp_dir!(), "ash_storage_disk_direct_upload_test"),
           base_url: "/storage/files",
           upload_url: "/storage/uploads",
           secret: "disk-direct-upload-test-secret-0123456789"}
      ]
  end

  defmodule Host do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service :local
      blob_resource AshStorage.DiskDirectUploadTest.Storage.Blob
      attachment_resource AshStorage.DiskDirectUploadTest.Storage.Attachment

      has_one_attached :notes do
        max_size 100
        content_types ["text/plain"]
        analyzer(AshStorage.Test.TestAnalyzer)
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]

      update :attach_notes_blob do
        require_atomic? false
        argument :notes_blob_id, :string, allow_nil?: true
        change attach_blob(:notes, argument: :notes_blob_id)
      end
    end
  end

  alias __MODULE__.{Host, Storage}

  setup do
    File.rm_rf!(@root)
    on_exit(fn -> File.rm_rf!(@root) end)
  end

  @plug_opts AshStorage.Plug.DiskUpload.init(blob_resource: Storage.Blob, service: :local)

  # What a browser does with the upload's target, to the plug mounted at
  # `/storage/uploads`
  defp send_upload(upload, body) do
    "/storage/uploads" <> path = upload.url

    Enum.reduce(upload.headers, conn(upload.method, path, body), fn {name, value}, conn ->
      Plug.Conn.put_req_header(conn, name, value)
    end)
    |> AshStorage.Plug.DiskUpload.call(@plug_opts)
  end

  defp attach(upload) do
    Host
    |> Ash.create!(%{})
    |> Ash.Changeset.for_update(:attach_notes_blob, %{notes_blob_id: upload.signed_blob_id})
    |> Ash.update()
  end

  test "a file sent to the target is attached, and analyzed" do
    data = "one\ntwo\nthree"

    assert {:ok, upload} =
             Operations.prepare_direct_upload(Host, :notes,
               filename: "notes.txt",
               content_type: "text/plain",
               byte_size: byte_size(data),
               checksum: "sha256:" <> Base.encode64(:crypto.hash(:sha256, data))
             )

    assert upload.method == :put
    assert upload.headers == %{"content-type" => "application/octet-stream"}

    assert send_upload(upload, data).status == 201

    assert {:ok, host} = attach(upload)
    blob = host.__metadata__[:notes_blob]
    assert blob.state == :stored
    assert blob.byte_size == byte_size(data)
    assert blob.analysis["test_analyzer"]["line_count"] == 3
    assert File.read!(Path.join(@root, blob.key)) == data
  end

  test "a declared MD5 is refused when the upload is prepared" do
    assert {:error, %Ash.Error.Changes.InvalidArgument{field: :checksum}} =
             Operations.prepare_direct_upload(Host, :notes,
               filename: "notes.txt",
               content_type: "text/plain",
               byte_size: 5,
               checksum: Base.encode64(:erlang.md5("hello"))
             )
  end

  test "a target the plug refused leaves a blob that is not attached" do
    assert {:ok, upload} =
             Operations.prepare_direct_upload(Host, :notes,
               filename: "notes.txt",
               content_type: "text/plain",
               byte_size: 5
             )

    assert send_upload(upload, "hello!").status == 413
    blob = prepared_blob!(upload, Storage.Blob)
    refute File.exists?(Path.join(@root, blob.key))
    assert {:error, _} = attach(upload)
  end
end
