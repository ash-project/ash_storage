defmodule AshStorage.UrlTest do
  use AshStorage.StorageCase, async: false

  defp create_post!(title \\ "test post") do
    AshStorage.Test.Post
    |> Ash.Changeset.for_create(:create, %{title: title})
    |> Ash.create!()
  end

  describe "has_one URL calculation" do
    test "returns nil when no attachment" do
      post = create_post!() |> Ash.load!(:cover_image_url)
      assert post.cover_image_url == nil
    end

    test "returns URL when attachment exists" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "data",
          filename: "photo.jpg",
          content_type: "image/jpeg"
        )

      post = Ash.load!(post, :cover_image_url)
      assert post.cover_image_url == "http://test.local/storage/#{blob.key}"
    end
  end

  describe "has_many URL calculation" do
    test "returns empty list when no attachments" do
      post = create_post!() |> Ash.load!(:documents_urls)
      assert post.documents_urls == []
    end

    test "returns list of URLs when attachments exist" do
      post = create_post!()

      {:ok, %{blob: blob1}} =
        AshStorage.Operations.attach(post, :documents, "doc1",
          filename: "a.txt",
          content_type: "text/plain"
        )

      {:ok, %{blob: blob2}} =
        AshStorage.Operations.attach(post, :documents, "doc2",
          filename: "b.txt",
          content_type: "text/plain"
        )

      post = Ash.load!(post, :documents_urls)

      expected =
        [blob1.key, blob2.key]
        |> Enum.map(&"http://test.local/storage/#{&1}")
        |> Enum.sort()

      assert Enum.sort(post.documents_urls) == expected
    end
  end

  describe "attachment URL calculation" do
    test "returns URL for has_one attachment" do
      post = create_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :cover_image, "data",
          filename: "photo.jpg",
          content_type: "image/jpeg"
        )

      post = Ash.load!(post, cover_image: [:url])
      assert post.cover_image.url == "http://test.local/storage/#{blob.key}"
    end

    test "returns URLs for has_many attachments" do
      post = create_post!()

      {:ok, %{blob: blob1}} =
        AshStorage.Operations.attach(post, :documents, "doc1",
          filename: "a.txt",
          content_type: "text/plain"
        )

      {:ok, %{blob: blob2}} =
        AshStorage.Operations.attach(post, :documents, "doc2",
          filename: "b.txt",
          content_type: "text/plain"
        )

      post = Ash.load!(post, documents: [:url])

      urls =
        post.documents
        |> Enum.map(& &1.url)
        |> Enum.sort()

      expected =
        [blob1.key, blob2.key]
        |> Enum.map(&"http://test.local/storage/#{&1}")
        |> Enum.sort()

      assert urls == expected
    end
  end

  describe "attachment URL calculation with variants" do
    defp create_variant_post! do
      AshStorage.Test.VariantPost
      |> Ash.Changeset.for_create(:create, %{title: "test"})
      |> Ash.create!()
    end

    test "returns source blob URL when variants exist" do
      post = create_variant_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :document, "hello",
          filename: "test.txt",
          content_type: "text/plain"
        )

      post = Ash.load!(post, document: [:url])
      assert post.document.url == "http://test.local/storage/#{blob.key}"
    end

    test "source blob URL is distinct from variant URLs" do
      post = create_variant_post!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :document, "hello",
          filename: "test.txt",
          content_type: "text/plain"
        )

      post = Ash.load!(post, [:document_eager_uppercase_url, document: [:url]])
      variants = Ash.load!(blob, :variants).variants
      variant = Enum.find(variants, &(&1.variant_name == "eager_uppercase"))

      # Attachment url is the source blob URL
      # Variant url is a different blob's URL
      assert variant.key != blob.key
      assert post.document.url == "http://test.local/storage/#{blob.key}"
      assert post.document_eager_uppercase_url == "http://test.local/storage/#{variant.key}"
    end
  end

  describe "blob metadata on the url/3 call" do
    @describetag :tmp_dir

    defp use_service(service) do
      Application.put_env(:ash_storage, AshStorage.Test.Blob, services: [variant: service])
      on_exit(fn -> Application.delete_env(:ash_storage, AshStorage.Test.Blob) end)
    end

    defp variant_post_with_document! do
      post =
        AshStorage.Test.VariantPost
        |> Ash.Changeset.for_create(:create, %{title: "test"})
        |> Ash.create!()

      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(post, :document, "hello",
          filename: "notes.txt",
          content_type: "text/plain"
        )

      post =
        Ash.load!(post, [:document_eager_uppercase_url, document: [:url, blob: :variants]])

      variant = Enum.find(post.document.blob.variants, &(&1.variant_name == "eager_uppercase"))
      {post, blob, variant}
    end

    # Two notes, each with its eager variant; returns the variant blobs.
    defp variant_post_with_notes! do
      post =
        AshStorage.Test.VariantPost
        |> Ash.Changeset.for_create(:create, %{title: "test"})
        |> Ash.create!()

      for filename <- ["a.txt", "b.txt"] do
        {:ok, _} =
          AshStorage.Operations.attach(post, :notes, filename,
            filename: filename,
            content_type: "text/plain"
          )
      end

      post = Ash.load!(post, [:notes_eager_uppercase_urls, notes: [blob: :variants]])
      variants = Enum.flat_map(post.notes, & &1.blob.variants)
      assert length(variants) == 2
      {post, variants}
    end

    test "a Disk attachment URL is the key, which ends in the type's extension", %{
      tmp_dir: tmp_dir
    } do
      use_service({AshStorage.Service.Disk, root: tmp_dir, base_url: "/files"})

      {post, blob, _variant} = variant_post_with_document!()

      assert post.document.url == "/files/#{blob.key}"
      assert Path.extname(blob.key) == ".txt"
    end

    test "a Disk URL carries the filename of a blob whose key has no extension", %{
      tmp_dir: tmp_dir
    } do
      use_service({AshStorage.Service.Disk, root: tmp_dir, base_url: "/files"})

      {post, blob, _variant} = variant_post_with_document!()
      Ash.Seed.update!(blob, %{key: "stored-before"})

      assert Ash.load!(post, document: :url).document.url ==
               "/files/stored-before?filename=notes.txt"
    end

    test "Plug.DiskServe sends a file and a variant of another type with their types", %{
      tmp_dir: tmp_dir
    } do
      use_service({AshStorage.Service.Disk, root: tmp_dir, base_url: "/files"})
      post = Ash.create!(AshStorage.Test.VariantPost, %{title: "test"})

      {:ok, _} =
        AshStorage.Operations.attach(post, :document, "<p>hello</p>",
          filename: "page",
          content_type: "text/html"
        )

      post = Ash.load!(post, [:document_url, :document_uppercase_url])
      opts = AshStorage.Plug.DiskServe.init(root: tmp_dir, inline: ["text/plain"])

      for {"/files" <> path, type, body} <- [
            {post.document_url, "text/html", "<p>hello</p>"},
            {post.document_uppercase_url, "text/plain", "<P>HELLO</P>"}
          ] do
        refute path =~ "?"
        conn = :get |> Plug.Test.conn(path) |> AshStorage.Plug.DiskServe.call(opts)
        assert {conn.status, conn.resp_body} == {200, body}
        assert [content_type] = Plug.Conn.get_resp_header(conn, "content-type")
        assert content_type =~ type
      end
    end

    test "a Disk variant URL is the variant's key", %{tmp_dir: tmp_dir} do
      use_service({AshStorage.Service.Disk, root: tmp_dir, base_url: "/files"})

      {post, _blob, variant} = variant_post_with_document!()

      assert post.document_eager_uppercase_url ==
               "/files/#{variant.key}"
    end

    test "Disk variant URLs of a has_many attachment are the variants' keys", %{
      tmp_dir: tmp_dir
    } do
      use_service({AshStorage.Service.Disk, root: tmp_dir, base_url: "/files"})

      {post, variants} = variant_post_with_notes!()

      expected = Enum.map(variants, &"/files/#{&1.key}")
      assert Enum.sort(post.notes_eager_uppercase_urls) == Enum.sort(expected)
    end

    test "signed Disk variant URLs of a has_many attachment sign each variant blob's metadata",
         %{tmp_dir: tmp_dir} do
      secret = "url-test-secret-32bytes!!!!!!!!!"

      use_service(
        {AshStorage.Service.Disk, root: tmp_dir, base_url: "/files", url_secret: secret}
      )

      {post, variants} = variant_post_with_notes!()

      signed =
        for url <- post.notes_eager_uppercase_urls do
          "/files/" <> rest = url
          [key, "token=" <> token] = String.split(rest, "?")
          {:ok, claims} = AshStorage.Token.verify(token, secret, purpose: :download)
          {key, claims["f"], claims["t"]}
        end

      expected = Enum.map(variants, &{&1.key, &1.filename, &1.content_type})
      assert Enum.sort(signed) == Enum.sort(expected)
    end

    test "Disk URLs of a has_many attachment are the blobs' keys", %{tmp_dir: tmp_dir} do
      Application.put_env(:ash_storage, AshStorage.Test.Blob,
        services: [
          mirrored_documents: {AshStorage.Service.Disk, root: tmp_dir, base_url: "/files"}
        ]
      )

      on_exit(fn -> Application.delete_env(:ash_storage, AshStorage.Test.Blob) end)

      post =
        AshStorage.Test.ConfigurablePost
        |> Ash.Changeset.for_create(:create, %{title: "test"})
        |> Ash.create!()

      blobs =
        for filename <- ["a.txt", "b.txt"] do
          {:ok, %{blob: blob}} =
            AshStorage.Operations.attach(post, :mirrored_documents, filename,
              filename: filename,
              content_type: "text/plain"
            )

          blob
        end

      post = Ash.load!(post, :mirrored_documents_urls)

      expected = Enum.map(blobs, &"/files/#{&1.key}")
      assert Enum.sort(post.mirrored_documents_urls) == Enum.sort(expected)
    end

    test "the service sees the blob's content type and filename, and no disposition" do
      use_service({AshStorage.Test.ContextCapturingService, []})

      {_post, blob, variant} = variant_post_with_document!()

      for {key, filename} <- [{blob.key, "notes.txt"}, {variant.key, "eager_uppercase_notes.txt"}] do
        ctx = AshStorage.Test.ContextCapturingService.captured_url_context(key)

        refute Keyword.has_key?(ctx.service_opts, :original_filename)

        assert AshStorage.Test.ContextCapturingService.captured_url_options(key) ==
                 %AshStorage.Service.UrlOptions{content_type: "text/plain", filename: filename}
      end
    end

    test "a service that does not grant :url fails the calculation" do
      use_service({AshStorage.Service.Test, []})
      {post, _blob, _variant} = variant_post_with_document!()
      use_service({AshStorage.Test.NoUrlService, []})

      for load <- [[document: [:url]], :document_eager_uppercase_url] do
        assert {:error, error} = Ash.load(post, load, reuse_values?: false)
        assert Exception.message(error) =~ "does not support :url"
      end
    end
  end
end
