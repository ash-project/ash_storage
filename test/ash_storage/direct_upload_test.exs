defmodule AshStorage.DirectUploadTest do
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers,
    only: [direct_upload!: 4, prepared_blob!: 2, signed_id: 3, signed_id: 4]

  require Ash.Query

  alias AshStorage.Operations

  defmodule CountingService do
    @moduledoc false
    # The Test service, telling the test process about every read
    use AshStorage.Test.DelegatingService

    @impl true
    def stream(key, ctx, opts) do
      send(self(), {:download, key})
      AshStorage.Service.Test.stream(key, ctx, opts)
    end

    @impl true
    def head(key, ctx) do
      send(self(), {:head, key})
      AshStorage.Service.Test.head(key, ctx)
    end
  end

  defmodule FormService do
    @moduledoc false
    # A service that signs a POST form, with its fields and headers and the
    # time its target expires, which the test process puts, and tells the
    # test process the request it got
    use AshStorage.Test.DelegatingService

    @impl true
    def direct_upload(_key, _ctx, request) do
      send(self(), {:direct_upload_request, request})
      answer(Process.get({__MODULE__, :answer}))
    end

    # the answer the test process put, else a target
    defp answer(nil) do
      {:ok,
       %AshStorage.DirectUpload.Target{
         url: "https://upload.example/bucket",
         method: :post,
         headers: %{"x-extra" => "1"},
         fields: %{"key" => "k", "policy" => "p"},
         expires_at: Process.get(__MODULE__),
         checksum_algorithm: :md5
       }}
    end

    defp answer(answer), do: answer
  end

  # A polymorphic attachment resource for the hosts of this file
  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [
        {"counting_post", AshStorage.DirectUploadTest.CountingPost},
        {"form_post", AshStorage.DirectUploadTest.FormPost}
      ]
  end

  defmodule CountingPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:counting)
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.DirectUploadTest.Storage.Attachment)

      has_one_attached(:plain)

      has_one_attached :images_only do
        analyzer(AshStorage.Test.ImageAnalyzer)
      end

      has_one_attached :analyzed do
        analyzer(AshStorage.Test.TestAnalyzer)
      end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]

      for name <- [:plain, :images_only, :analyzed] do
        update :"attach_#{name}_blob" do
          require_atomic? false
          argument :blob_id, :string, allow_nil?: true

          change {AshStorage.Changes.AttachBlob, argument: :blob_id, attachment: name}
        end
      end
    end
  end

  defmodule FormPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service(:form)
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.DirectUploadTest.Storage.Attachment)

      has_one_attached(:form)
      has_one_attached :small, max_size: 10, content_types: ["text/plain"]
      has_one_attached :unlimited, max_size: :infinity
      has_one_attached :fixed, path: fn _ctx, _changeset -> "direct/fixed" end
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]
    end
  end

  defmodule FailingRead do
    @moduledoc false
    # Fails a read when the calling process holds an error under this module
    use Ash.Resource.Preparation

    @impl true
    def prepare(query, _opts, _context) do
      case Process.get(__MODULE__) do
        nil -> query
        error -> Ash.Query.add_error(query, error)
      end
    end
  end

  defmodule FailingStorage.Blob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage.BlobResource]

    ets do
      private? true
    end

    blob do
      signing_secret "ash-storage-test-signing-secret-0123456789"
    end

    services do
      service :test, {AshStorage.Service.Test, []}
    end

    preparations do
      prepare AshStorage.DirectUploadTest.FailingRead
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule FailingStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.DirectUploadTest.FailingStorage.Blob,
      host: AshStorage.DirectUploadTest.FailingPost
  end

  defmodule FailingPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service :test
      blob_resource AshStorage.DirectUploadTest.FailingStorage.Blob
      attachment_resource AshStorage.DirectUploadTest.FailingStorage.Attachment
      has_one_attached :cover
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]

      update :attach_cover_blob do
        require_atomic? false
        argument :blob_id, :string
        change attach_blob(:cover, argument: :blob_id)
      end
    end
  end

  defmodule RefusingStorage.Blob do
    @moduledoc false
    # Forbids `read_blobs`, and does not filter it, to an actor that is blocked
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshStorage.BlobResource]

    ets do
      private? true
    end

    blob do
      signing_secret "ash-storage-test-signing-secret-0123456789"
    end

    services do
      service :test, {AshStorage.Service.Test, []}
    end

    policies do
      policy action(:read_blobs) do
        access_type :strict
        forbid_if actor_attribute_equals(:blocked, true)
        authorize_if always()
      end

      policy always() do
        authorize_if always()
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule RefusingStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.DirectUploadTest.RefusingStorage.Blob,
      host: AshStorage.DirectUploadTest.RefusingPost
  end

  defmodule RefusingPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service :test
      blob_resource AshStorage.DirectUploadTest.RefusingStorage.Blob
      attachment_resource AshStorage.DirectUploadTest.RefusingStorage.Attachment
      has_one_attached :cover
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]

      update :attach_cover_blob do
        require_atomic? false
        argument :blob_id, :string
        change attach_blob(:cover, argument: :blob_id)
      end
    end
  end

  defp attach_counting(post, name, blob) do
    post
    |> Ash.Changeset.for_update(:"attach_#{name}_blob", %{
      blob_id: signed_id(blob, CountingPost, name)
    })
    |> Ash.update()
  end

  defp create_post!(title \\ "test post") do
    AshStorage.Test.Post
    |> Ash.Changeset.for_create(:create, %{title: title})
    |> Ash.create!()
  end

  describe "prepare_direct_upload/3" do
    test "creates blob and returns upload info" do
      {:ok, result} =
        Operations.prepare_direct_upload(AshStorage.Test.Post, :cover_image,
          filename: "photo.jpg",
          content_type: "image/jpeg",
          byte_size: 12_345
        )

      blob = prepared_blob!(result, AshStorage.Test.Blob)
      assert blob.filename == "photo.jpg"
      assert blob.content_type == "image/jpeg"
      assert blob.byte_size == 12_345
      assert blob.service_name == "test"

      assert result.url =~ "http://test.local/storage/direct/"
      assert result.method == :put
    end

    test "returns a DirectUpload, which holds no blob" do
      {:ok, result} =
        Operations.prepare_direct_upload(AshStorage.Test.Post, :cover_image,
          filename: "a.jpg",
          byte_size: 5
        )

      assert %AshStorage.DirectUpload{
               signed_blob_id: "v1." <> _,
               signed_blob_id_expires_at: %DateTime{} = id_expires_at,
               url: "http://test.local/storage/direct/" <> _,
               method: :put,
               headers: %{"content-type" => "application/octet-stream", "content-length" => "5"},
               fields: %{},
               expires_at: %DateTime{}
             } = result

      refute Map.has_key?(result, :blob)
      assert DateTime.to_unix(id_expires_at) == claims(result.signed_blob_id)["e"]
    end

    test "passes what the client declared and copies the service's target" do
      expires_at = ~U[2030-01-02 03:04:05Z]
      Process.put(FormService, expires_at)
      md5 = :erlang.md5("photo") |> Base.encode64()

      {:ok, result} =
        Operations.prepare_direct_upload(FormPost, :form,
          filename: "a.jpg",
          content_type: "image/jpeg",
          byte_size: 5,
          checksum: md5
        )

      assert_received {:direct_upload_request,
                       %AshStorage.DirectUpload.Request{
                         filename: "a.jpg",
                         content_type: "image/jpeg",
                         byte_size: 5,
                         checksum: {:md5, ^md5},
                         expires_in: 900,
                         max_size: 50_000_000
                       }}

      assert %AshStorage.DirectUpload{
               url: "https://upload.example/bucket",
               method: :post,
               headers: %{"x-extra" => "1"},
               fields: %{"key" => "k", "policy" => "p"},
               expires_at: ^expires_at
             } = result
    end

    test "a service answering with a map fails the call and leaves no row" do
      Process.put({FormService, :answer}, {:ok, %{url: "https://upload.example", method: :put}})
      before = Ash.count!(AshStorage.Test.Blob)

      assert {:error, %ArgumentError{message: message}} =
               Operations.prepare_direct_upload(FormPost, :form, filename: "a.jpg", byte_size: 5)

      assert message =~ "FormService.direct_upload/3 must return"
      refute message =~ "upload.example"
      assert Ash.count!(AshStorage.Test.Blob) == before
    end

    test "fills in what the client did not declare, but a checksum" do
      {:ok, _} =
        Operations.prepare_direct_upload(FormPost, :form, filename: "a.jpg", byte_size: 5)

      assert_received {:direct_upload_request,
                       %AshStorage.DirectUpload.Request{
                         filename: "a.jpg",
                         content_type: "application/octet-stream",
                         byte_size: 5,
                         checksum: nil,
                         expires_in: 900,
                         max_size: 50_000_000
                       }}
    end

    test "encodes to JSON" do
      {:ok, result} =
        Operations.prepare_direct_upload(AshStorage.Test.Post, :cover_image,
          filename: "a.jpg",
          byte_size: 5
        )

      assert %{
               "signed_blob_id" => id,
               "signed_blob_id_expires_at" => id_expires_at,
               "url" => url,
               "method" => "put",
               "headers" => %{"content-type" => "application/octet-stream"},
               "fields" => %{},
               "expires_at" => expires_at
             } = result |> Jason.encode!() |> Jason.decode!()

      assert id == result.signed_blob_id
      assert url == result.url
      assert id_expires_at == DateTime.to_iso8601(result.signed_blob_id_expires_at)
      assert expires_at == DateTime.to_iso8601(result.expires_at)
    end

    test "generates a unique key for each upload" do
      {:ok, result1} =
        Operations.prepare_direct_upload(AshStorage.Test.Post, :cover_image,
          filename: "a.jpg",
          byte_size: 5
        )

      {:ok, result2} =
        Operations.prepare_direct_upload(AshStorage.Test.Post, :cover_image,
          filename: "b.jpg",
          byte_size: 5
        )

      refute prepared_blob!(result1, AshStorage.Test.Blob).key ==
               prepared_blob!(result2, AshStorage.Test.Blob).key
    end

    test "stores metadata on blob" do
      {:ok, result} =
        Operations.prepare_direct_upload(AshStorage.Test.Post, :cover_image,
          filename: "photo.jpg",
          byte_size: 5,
          metadata: %{"width" => 800, "height" => 600}
        )

      assert prepared_blob!(result, AshStorage.Test.Blob).metadata == %{
               "width" => 800,
               "height" => 600
             }
    end

    test "returns error for unknown attachment" do
      assert {:error, %AshStorage.Error.NotDeclared{kind: :attachment, name: :nonexistent}} =
               Operations.prepare_direct_upload(AshStorage.Test.Post, :nonexistent,
                 filename: "f.txt",
                 byte_size: 5
               )
    end
  end

  describe "AttachBlob change on update" do
    test "re-attaching an already attached has_many blob is a no-op" do
      post = create_post!()

      {:ok, %{signed_blob_id: signed_id} = upload} =
        Operations.prepare_direct_upload(AshStorage.Test.Post, :documents,
          filename: "doc.pdf",
          byte_size: 3
        )

      blob = prepared_blob!(upload, AshStorage.Test.Blob)
      :ok = AshStorage.Service.Test.put_direct(upload, "pdf")

      for _ <- 1..2 do
        post
        |> Ash.Changeset.for_update(:attach_document_blob, %{document_blob_id: signed_id})
        |> Ash.update!()
      end

      post = Ash.load!(post, documents: :blob)
      assert [%{blob: %{id: blob_id}}] = post.documents
      assert blob_id == blob.id
    end

    test "returns error for nonexistent blob" do
      post = create_post!()
      blob = direct_upload!(AshStorage.Test.Post, :cover_image, "gone", [])
      signed_id = signed_id(blob, AshStorage.Test.Post, :cover_image)
      Ash.destroy!(blob, action: :destroy_blob)

      for id <- [signed_id, Ash.UUID.generate()] do
        assert {:error, %Ash.Error.Invalid{errors: [error]}} =
                 post
                 |> Ash.Changeset.for_update(:attach_blob, %{cover_image_blob_id: id})
                 |> Ash.update()

        assert %Ash.Error.Changes.InvalidArgument{
                 field: :cover_image_blob_id,
                 message: "is not a valid signed blob id"
               } = error
      end
    end

    test "a read of the blob that fails is that error and not an invalid id" do
      blob = direct_upload!(FailingPost, :cover, "x", [])
      post = Ash.create!(FailingPost)

      changeset =
        Ash.Changeset.for_update(post, :attach_cover_blob, %{
          blob_id: signed_id(blob, FailingPost, :cover)
        })

      Process.put(
        FailingRead,
        Ash.Error.Unknown.UnknownError.exception(error: "the database is gone")
      )

      {result, log} = ExUnit.CaptureLog.with_log(fn -> Ash.update(changeset) end)

      assert {:error, %Ash.Error.Unknown{} = error} = result
      assert Exception.message(error) =~ "the database is gone"
      refute Exception.message(error) =~ "signed blob id"
      assert log =~ blob.id
      assert log =~ "the database is gone"

      # the id is as good as it was
      Process.delete(FailingRead)
      assert {:ok, _} = Ash.update(changeset)
    end

    test "a read of the blob that is forbidden to the actor is that error, and is not logged" do
      blob = direct_upload!(RefusingPost, :cover, "x", [])
      post = Ash.create!(RefusingPost)
      params = %{blob_id: signed_id(blob, RefusingPost, :cover)}

      attach = fn actor ->
        post
        |> Ash.Changeset.for_update(:attach_cover_blob, params, actor: actor)
        |> Ash.update()
      end

      {result, log} = ExUnit.CaptureLog.with_log(fn -> attach.(%{blocked: true}) end)

      assert {:error, %Ash.Error.Forbidden{}} = result
      assert log == ""

      # the id is good for an actor who may read the blob
      assert {:ok, _} = attach.(%{blocked: false})
    end
  end

  describe "AttachBlob reads the object only when it has to" do
    test "no download without an analyzer or an eager variant" do
      post = Ash.create!(CountingPost, %{})
      blob = direct_upload!(CountingPost, :plain, "hello", filename: "f.txt")

      assert {:ok, _} = attach_counting(post, :plain, blob)
      refute_received {:download, _}
    end

    test "no download when no analyzer accepts the content type" do
      post = Ash.create!(CountingPost, %{})
      blob = direct_upload!(CountingPost, :images_only, "hello", filename: "f.txt")

      assert {:ok, _} = attach_counting(post, :images_only, blob)
      refute_received {:download, _}
    end

    test "one download for an eager analyzer that accepts the content type" do
      post = Ash.create!(CountingPost, %{})
      blob = direct_upload!(CountingPost, :analyzed, "one\ntwo", filename: "f.txt")

      assert {:ok, post} = attach_counting(post, :analyzed, blob)
      key = blob.key
      assert_received {:download, ^key}
      refute_received {:download, _}
      assert post.__metadata__[:analyzed_blob].analysis["test_analyzer"]["line_count"] == 2
    end

    test "the blob already attached, sent again, asks the service nothing" do
      post = Ash.create!(CountingPost, %{})
      blob = direct_upload!(CountingPost, :analyzed, "one\ntwo", filename: "f.txt")
      {:ok, post} = attach_counting(post, :analyzed, blob)
      analyzers = post.__metadata__[:analyzed_blob].ash_storage["analyzers"]
      flush_reads()

      assert {:ok, post} = attach_counting(post, :analyzed, blob)
      refute_received {:head, _}
      refute_received {:download, _}
      assert Ash.get!(AshStorage.Test.Blob, blob.id).ash_storage["analyzers"] == analyzers
      assert post.__metadata__[:analyzed_attachment].blob_id == blob.id
    end
  end

  describe "AttachBlob on an upsert" do
    test "re-sending the blob the record already has does not derive it again" do
      blob = direct_upload!(AshStorage.Test.Matrix.Plain.Post, :doc, "shout", filename: "f.txt")
      signed_id = signed_id(blob, AshStorage.Test.Matrix.Plain.Post, :doc)

      for _ <- 1..2 do
        Ash.create!(AshStorage.Test.Matrix.Plain.Post, %{slug: "resent", doc_blob_id: signed_id},
          action: :upsert_with_doc_blob
        )
      end

      assert [%{variant_name: "upper"}] = Ash.load!(blob, :variants).variants
    end
  end

  describe "AttachBlob refuses blobs that cannot be attached" do
    test "an unknown blob id fails a create before the record is written" do
      blob = direct_upload!(AshStorage.Test.Post, :cover_image, "gone", [])
      signed_id = signed_id(blob, AshStorage.Test.Post, :cover_image)
      Ash.destroy!(blob, action: :destroy_blob)

      for id <- [signed_id, Ash.UUID.generate()] do
        assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.InvalidArgument{}]}} =
                 AshStorage.Test.Post
                 |> Ash.Changeset.for_create(:create_with_blob, %{
                   title: "never written",
                   cover_image_blob_id: id
                 })
                 |> Ash.create()
      end

      assert [] =
               AshStorage.Test.Post
               |> Ash.Query.filter(title == "never written")
               |> Ash.read!()
    end
  end

  # Signed blob ids (#110): every id that cannot be used here gets one error,
  # without a read of the service, and nothing is written
  describe "AttachBlob takes a signed blob id" do
    setup do
      %{post: Ash.create!(CountingPost, %{})}
    end

    defp refused(post, name, id, opts \\ []) do
      result =
        post
        |> Ash.Changeset.for_update(:"attach_#{name}_blob", %{blob_id: id}, opts)
        |> Ash.update()

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.InvalidArgument{} = error]}} =
               result

      assert error.field == :blob_id
      refute_received {:head, _}
      refute_received {:download, _}
      assert Ash.load!(post, :plain).plain == nil
      error.message
    end

    test "refuses every id it cannot use with the same error", %{post: post} do
      blob = direct_upload!(CountingPost, :plain, "x", [])
      valid = signed_id(blob, CountingPost, :plain)
      [version, payload, signature] = String.split(valid, ".")

      tampered =
        [
          version,
          payload,
          String.replace(signature, ~r/^./, fn c -> if c == "A", do: "B", else: "A" end)
        ]
        |> Enum.join(".")

      source = direct_upload!(AshStorage.Test.Post, :cover_image, "shout", [])

      variant =
        Ash.Seed.seed!(AshStorage.Test.Blob, %{
          key: "variant-#{System.unique_integer([:positive])}",
          filename: "v.txt",
          service_name: "counting",
          state: :stored,
          variant_of_blob_id: source.id,
          variant_name: "v",
          variant_digest: "d"
        })

      marked = direct_upload!(CountingPost, :plain, "marked", [])
      marked_id = signed_id(marked, CountingPost, :plain)
      Ash.Seed.update!(marked, %{state: :purging})

      destroyed = direct_upload!(CountingPost, :plain, "gone", [])
      destroyed_id = signed_id(destroyed, CountingPost, :plain)
      Ash.destroy!(destroyed, action: :destroy_blob)

      ids = [
        raw_key: to_string(blob.id),
        tampered: tampered,
        another_attachment: signed_id(blob, CountingPost, :analyzed),
        another_host: signed_id(blob, AshStorage.Test.Matrix.Plain.Post, :plain),
        another_tenant: signed_id(blob, CountingPost, :plain, tenant: "other"),
        another_actor: signed_id(blob, CountingPost, :plain, actor: "alice", bind_actor?: true),
        variant: resign(valid, variant.id),
        purging: marked_id,
        destroyed: destroyed_id
      ]

      flush_reads()

      for {name, id} <- ids do
        assert refused(post, :plain, id, actor: "bob") == "is not a valid signed blob id",
               inspect(name)
      end
    end

    test "reads no blob before the id is verified", %{post: post} do
      blob = direct_upload!(CountingPost, :plain, "x", [])
      flush_reads()

      id = signed_id(blob, CountingPost, :plain)
      [version, payload, signature] = String.split(id, ".")

      # a raw key, an id whose payload names the blob under a forged
      # signature, and an id signed for another attachment
      for refused_id <- [
            to_string(blob.id),
            Enum.join([version, payload, String.reverse(signature)], "."),
            signed_id(blob, CountingPost, :images_only)
          ] do
        refused(post, :plain, refused_id, tracer: Ash.Tracer.Simple)
        names = span_names(Ash.Tracer.Simple.gather_spans())
        assert names =~ "attach_plain_blob"
        refute names =~ "read_blobs", refused_id
      end

      post
      |> Ash.Changeset.for_update(:attach_plain_blob, %{blob_id: id}, tracer: Ash.Tracer.Simple)
      |> Ash.update!()

      assert span_names(Ash.Tracer.Simple.gather_spans()) =~ "read_blobs"
    end

    test "refuses an expired id with its own message", %{post: post} do
      blob = direct_upload!(CountingPost, :plain, "x", [])

      expired =
        resign(signed_id(blob, CountingPost, :plain), blob.id,
          issued_at: now() - 120,
          expires_in: 60
        )

      flush_reads()

      assert refused(post, :plain, expired) == "is an expired signed blob id"
    end

    test "logs why it refused an id, without the id", %{post: post} do
      blob = direct_upload!(CountingPost, :plain, "x", [])
      id = signed_id(blob, CountingPost, :analyzed)
      Logger.put_module_level(AshStorage.Pipeline.SignedId, :debug)
      on_exit(fn -> Logger.delete_module_level(AshStorage.Pipeline.SignedId) end)

      log = ExUnit.CaptureLog.capture_log([level: :debug], fn -> refused(post, :plain, id) end)

      assert log =~ "it was signed for another attachment"
      refute log =~ id |> String.split(".") |> Enum.at(1)
    end

    test "attaches one id to several records of the host, also on a create" do
      blob = direct_upload!(AshStorage.Test.Post, :cover_image, "shared", [])
      id = signed_id(blob, AshStorage.Test.Post, :cover_image)

      for title <- ["one", "two"] do
        post = create_post!(title)

        post
        |> Ash.Changeset.for_update(:attach_blob, %{cover_image_blob_id: id})
        |> Ash.update!()

        assert Ash.load!(post, cover_image: :blob).cover_image.blob.id == blob.id
      end

      created =
        AshStorage.Test.Post
        |> Ash.Changeset.for_create(:create_with_blob, %{title: "three", cover_image_blob_id: id})
        |> Ash.create!()

      assert Ash.load!(created, cover_image: :blob).cover_image.blob.id == blob.id
    end

    test "needs the actor an id is bound to", %{post: post} do
      blob = direct_upload!(CountingPost, :plain, "x", [])
      id = signed_id(blob, CountingPost, :plain, actor: "alice", bind_actor?: true)
      flush_reads()

      assert refused(post, :plain, id, actor: "bob") == "is not a valid signed blob id"
      assert refused(post, :plain, id) == "is not a valid signed blob id"

      assert {:ok, post} =
               post
               |> Ash.Changeset.for_update(:attach_plain_blob, %{blob_id: id}, actor: "alice")
               |> Ash.update()

      assert post.__metadata__[:plain_blob].id == blob.id
    end
  end

  describe "a blob resource without a signing_secret" do
    setup do
      module = no_secret_post()
      %{module: module, post: Ash.create!(module, %{})}
    end

    test "attaches nothing for a nil argument", %{module: module, post: post} do
      assert {:ok, _} =
               post
               |> Ash.Changeset.for_update(:attach_cover_blob, %{blob_id: nil})
               |> Ash.update()

      assert Ash.load!(post, :cover).cover == nil
      assert module
    end

    test "raises for an id, naming the blob resource", %{post: post} do
      error =
        assert_raise Ash.Error.Unknown, fn ->
          post
          |> Ash.Changeset.for_update(:attach_cover_blob, %{blob_id: "v1.e30.x"})
          |> Ash.update()
        end

      assert Exception.message(error) =~ "AshStorage.DirectUploadTest.NoSecret.Blob"
      assert Exception.message(error) =~ "signing_secret"
    end

    test "prepares no direct upload, before a row is written" do
      assert_raise ArgumentError, ~r/NoSecret.Blob has no signing_secret/, fn ->
        Operations.prepare_direct_upload(no_secret_post(), :cover,
          filename: "f.txt",
          byte_size: 5
        )
      end

      assert Ash.read!(AshStorage.DirectUploadTest.NoSecret.Blob, action: :read_blobs) == []
    end
  end

  describe "prepare_direct_upload/3 signs the id it returns" do
    test "for the attachment, a day by default, and the id attaches" do
      {:ok, %{signed_blob_id: id} = upload} =
        Operations.prepare_direct_upload(CountingPost, :plain, filename: "f.txt", byte_size: 1)

      blob = prepared_blob!(upload, AshStorage.Test.Blob)

      assert %{"b" => b, "r" => r, "a" => "plain", "i" => i, "e" => e} = claims(id)
      assert b == blob.id
      assert r == inspect(CountingPost)
      assert e - i == 86_400

      :ok = AshStorage.Service.Test.put_direct(upload, "x")

      post = Ash.create!(CountingPost, %{})

      assert {:ok, post} =
               post
               |> Ash.Changeset.for_update(:attach_plain_blob, %{blob_id: id})
               |> Ash.update()

      assert post.__metadata__[:plain_blob].id == blob.id
    end

    test "with :expires_in and bind_actor?" do
      {:ok, %{signed_blob_id: id}} =
        Operations.prepare_direct_upload(CountingPost, :plain,
          filename: "f.txt",
          byte_size: 5,
          expires_in: 600,
          bind_actor?: true,
          actor: "alice"
        )

      assert %{"i" => i, "e" => e, "u" => _} = claims(id)
      assert e - i == 600
    end

    test "refuses a lifetime over the grace period and an actor it cannot bind, with no row" do
      before = Ash.read!(AshStorage.Test.Blob, action: :read_blobs)

      assert match?(
               {:error, %Ash.Error.Changes.InvalidArgument{field: :expires_in}},
               Operations.prepare_direct_upload(CountingPost, :plain,
                 filename: "f.txt",
                 byte_size: 5,
                 expires_in: 48 * 3_600 + 1
               )
             )

      for actor <- [nil, %{id: 1}] do
        assert match?(
                 {:error, %Ash.Error.Changes.InvalidArgument{field: :bind_actor?}},
                 Operations.prepare_direct_upload(CountingPost, :plain,
                   filename: "f.txt",
                   byte_size: 5,
                   bind_actor?: true,
                   actor: actor
                 )
               )
      end

      assert Ash.read!(AshStorage.Test.Blob, action: :read_blobs) == before
    end
  end

  defp no_secret_post do
    module = AshStorage.DirectUploadTest.NoSecret.Post

    unless Code.ensure_loaded?(module) do
      # Spark prints the verifier's report on this host as a warning
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        Code.compile_string("""
        defmodule AshStorage.DirectUploadTest.NoSecret do
          use AshStorage.Test.StorageResources,
            signing_secret: nil,
            host: AshStorage.DirectUploadTest.NoSecret.Post
        end

        defmodule AshStorage.DirectUploadTest.NoSecret.Post do
          use Ash.Resource,
            domain: AshStorage.Test.OpenDomain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshStorage]

          ets do
            private? true
          end

          storage do
            service(:test)
            blob_resource(AshStorage.DirectUploadTest.NoSecret.Blob)
            attachment_resource(AshStorage.DirectUploadTest.NoSecret.Attachment)
            has_one_attached(:cover)
          end

          attributes do
            uuid_primary_key :id
          end

          actions do
            defaults [:read, create: []]

            update :attach_cover_blob do
              require_atomic? false
              argument :blob_id, :string, allow_nil?: true
              change attach_blob(:cover, argument: :blob_id)
            end
          end
        end
        """)
      end)
    end

    module
  end

  defp now, do: System.system_time(:second)

  defp span_names(spans) do
    spans
    |> Enum.flat_map(fn span -> [span.name | [span_names(span.spans)]] end)
    |> Enum.join(" ")
  end

  defp claims(signed_id) do
    [_, payload, _] = String.split(signed_id, ".")
    payload |> Base.url_decode64!(padding: false) |> Jason.decode!()
  end

  # The claims of `signed_id` for the blob `key`, signed again with the test
  # secret and `opts`
  defp resign(signed_id, key, opts \\ []) do
    signed_id
    |> claims()
    |> Map.drop(["p", "i", "e"])
    |> Map.put("b", to_string(key))
    |> AshStorage.Token.sign(
      AshStorage.Test.Helpers.signing_secret(),
      [purpose: :attach_blob] ++ opts
    )
  end

  defp flush_reads do
    receive do
      {kind, _} when kind in [:head, :download] -> flush_reads()
    after
      0 -> :ok
    end
  end

  describe "prepare_direct_upload/3 declares the file before anything is written" do
    defp blob_count, do: Ash.count!(AshStorage.Test.Blob)

    defp prepare_form(name, opts),
      do: Operations.prepare_direct_upload(FormPost, name, [filename: "a.txt"] ++ opts)

    test "requires the size, without asking the service or writing a row" do
      before = blob_count()

      assert {:error, %Ash.Error.Changes.InvalidArgument{field: :byte_size} = error} =
               prepare_form(:form, [])

      assert error.message == "is required: the size of the file in bytes"

      for size <- [-1, 1.5, "5"] do
        assert {:error, %Ash.Error.Changes.InvalidArgument{field: :byte_size}} =
                 prepare_form(:form, byte_size: size)
      end

      refute_received {:direct_upload_request, _}
      assert blob_count() == before
    end

    test "takes a file of no bytes" do
      assert {:ok, upload} = prepare_form(:form, byte_size: 0)
      assert prepared_blob!(upload, AshStorage.Test.Blob).byte_size == 0
    end

    test "checks the declared size and type against the attachment's rules first" do
      before = blob_count()

      assert {:error, %Ash.Error.Changes.InvalidArgument{field: :byte_size, vars: vars}} =
               prepare_form(:small, byte_size: 11, content_type: "text/plain")

      assert vars == [rule: :max_size, max: 10, byte_size: 11]

      assert {:error, %Ash.Error.Changes.InvalidArgument{field: :content_type, vars: vars}} =
               prepare_form(:small, byte_size: 10, content_type: "text/html")

      assert vars[:rule] == :content_types

      # no type declared is application/octet-stream, which the rule refuses
      assert {:error, %Ash.Error.Changes.InvalidArgument{field: :content_type}} =
               prepare_form(:small, byte_size: 10)

      refute_received {:direct_upload_request, _}
      assert blob_count() == before

      assert {:ok, _} = prepare_form(:small, byte_size: 10, content_type: "text/plain")
    end

    test "tells the service the limit, nil for none" do
      {:ok, _} = prepare_form(:small, byte_size: 1, content_type: "text/plain")
      assert_received {:direct_upload_request, %{max_size: 10}}

      {:ok, _} = prepare_form(:unlimited, byte_size: 1)
      assert_received {:direct_upload_request, %{max_size: nil}}
    end

    test "a service that refuses leaves no row" do
      Process.put({FormService, :answer}, {:error, %AshStorage.Error.Unavailable{}})
      before = blob_count()

      assert {:error, %AshStorage.Error.Unavailable{}} = prepare_form(:form, byte_size: 5)
      assert_received {:direct_upload_request, _}
      assert blob_count() == before
    end

    test "a row that cannot be written returns its error and no target" do
      assert {:ok, _} = prepare_form(:fixed, byte_size: 5)
      before = blob_count()

      assert {:error, %AshStorage.Error.Invalid{reason: :taken, key: "direct/fixed"}} =
               prepare_form(:fixed, byte_size: 5)

      assert blob_count() == before
    end

    test "the upload's lifetime: 900 seconds, or :upload_expires_in up to the id's" do
      {:ok, _} = prepare_form(:form, byte_size: 5, upload_expires_in: 60)
      assert_received {:direct_upload_request, %{expires_in: 60}}

      {:ok, _} = prepare_form(:form, byte_size: 5, upload_expires_in: 600, expires_in: 600)
      assert_received {:direct_upload_request, %{expires_in: 600}}

      before = blob_count()

      assert {:error, %Ash.Error.Changes.InvalidArgument{field: :upload_expires_in} = error} =
               prepare_form(:form, byte_size: 5, upload_expires_in: 601, expires_in: 600)

      refute Exception.message(error) =~ "600"

      refute_received {:direct_upload_request, _}
      assert blob_count() == before

      # an id shorter than the default bounds the default
      {:ok, _} = prepare_form(:form, byte_size: 5, expires_in: 300)
      assert_received {:direct_upload_request, %{expires_in: 300}}

      assert_raise ArgumentError, ~r/invalid :upload_expires_in option 0/, fn ->
        prepare_form(:form, byte_size: 5, upload_expires_in: 0)
      end
    end

    test "the row records when the upload window closes" do
      Process.put(FormService, ~U[2030-01-02 03:04:05Z])
      {:ok, upload} = prepare_form(:form, byte_size: 5)

      assert prepared_blob!(upload, AshStorage.Test.Blob).ash_storage["upload"] == %{
               "expires_at" => DateTime.to_unix(~U[2030-01-02 03:04:05Z])
             }

      # a target that names no expiry: the requested lifetime from now
      Process.delete(FormService)
      now = System.system_time(:second)
      {:ok, upload} = prepare_form(:form, byte_size: 5, upload_expires_in: 120)

      %{"expires_at" => expires_at} =
        prepared_blob!(upload, AshStorage.Test.Blob).ash_storage["upload"]

      assert expires_at in (now + 120)..(now + 122)
    end

    test "a declared checksum is accepted in the algorithm the target names" do
      sha256 = "sha256:" <> Base.encode64(:crypto.hash(:sha256, "hello"))

      Process.put(
        {FormService, :answer},
        {:ok,
         %AshStorage.DirectUpload.Target{
           url: "https://upload.example",
           method: :put,
           checksum_algorithm: :sha256
         }}
      )

      assert {:ok, upload} = prepare_form(:form, byte_size: 5, checksum: sha256)
      assert prepared_blob!(upload, AshStorage.Test.Blob).checksum == sha256

      # the same target refuses an MD5, which it does not verify
      before = blob_count()

      assert {:error, %Ash.Error.Changes.InvalidArgument{field: :checksum}} =
               prepare_form(:form, byte_size: 5, checksum: Base.encode64(:erlang.md5("hello")))

      Process.put(
        {FormService, :answer},
        {:ok, %AshStorage.DirectUpload.Target{url: "https://upload.example", method: :put}}
      )

      assert {:error, %Ash.Error.Changes.InvalidArgument{field: :checksum}} =
               prepare_form(:form, byte_size: 5, checksum: sha256)

      assert blob_count() == before
    end
  end
end
