defmodule AshStorage.PolymorphicRecordTypeTest do
  use AshStorage.StorageCase, async: false

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Test.{MultipartEtagPost, StatefulPost}

  # A blob resource and a polymorphic attachment resource for the two hosts
  # below, with a service for each whose URLs start with the host's name
  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      services: [
        article: {AshStorage.Service.Test, base_url: "http://test.local/article"},
        profile: {AshStorage.Service.Test, base_url: "http://test.local/profile"}
      ],
      hosts: [
        {"article", AshStorage.PolymorphicRecordTypeTest.Article},
        {"profile", AshStorage.PolymorphicRecordTypeTest.Profile}
      ]
  end

  alias __MODULE__.Storage.Attachment

  # Two hosts that differ only in their name, so attachments on the same id
  # differ only in their record type. Each URL starts with the name of the
  # host it was made for.
  for name <- [Article, Profile] do
    defmodule Module.concat(__MODULE__, name) do
      @moduledoc false
      use Ash.Resource,
        domain: AshStorage.Test.OpenDomain,
        data_layer: Ash.DataLayer.Ets,
        extensions: [AshStorage]

      ets do
        private? true
      end

      storage do
        # `:article` or `:profile`
        service(
          __MODULE__
          |> Module.split()
          |> List.last()
          |> Macro.underscore()
          |> String.to_existing_atom()
        )

        blob_resource(AshStorage.PolymorphicRecordTypeTest.Storage.Blob)
        attachment_resource(AshStorage.PolymorphicRecordTypeTest.Storage.Attachment)

        has_one_attached :image do
          variant(:uppercase, AshStorage.Test.UppercaseVariant, generate: :eager)
        end

        has_many_attached :files do
          sort blob_id: :asc
          variant(:uppercase, AshStorage.Test.UppercaseVariant, generate: :eager)
        end
      end

      attributes do
        uuid_primary_key :id, writable?: true
      end

      aggregates do
        count :files_count, :files
      end

      actions do
        defaults [:read, :destroy, create: [:id], update: []]
      end
    end
  end

  alias __MODULE__.{Article, Profile}

  setup do
    id = Ash.UUID.generate()
    article = Ash.create!(Article, %{id: id})
    profile = Ash.create!(Profile, %{id: id})
    %{id: id, article: article, profile: profile}
  end

  defp text(opts), do: Keyword.merge([content_type: "text/plain"], opts)

  describe "record_type/1" do
    test "is the record type the host is listed with" do
      assert AshStorage.Info.record_type(Article) == "article"
      assert AshStorage.Info.record_type(Profile) == "profile"
      assert AshStorage.Info.record_type(MultipartEtagPost) == "multipart_etag_post"
    end

    test "is the same for the host's DSL state" do
      assert AshStorage.Info.record_type(Article.spark_dsl_config()) == "article"
    end

    test "is nil for a host whose attachment resource has belongs_to_resource for it" do
      assert AshStorage.Info.record_type(AshStorage.Test.Post) == nil
    end

    test "is nil for a resource without storage" do
      assert AshStorage.Info.record_type(AshStorage.Test.Blob) == nil
      assert AshStorage.Info.record_type(Attachment) == nil
    end

    test "matches what attach writes", %{profile: profile} do
      {:ok, %{attachment: attachment}} =
        Operations.attach(profile, :image, "p", text(filename: "p.txt"))

      assert attachment.record_type == "profile"
    end
  end

  describe "generated relationship" do
    test "polymorphic mode filters on name, record_type and the key cast to text" do
      for {resource, name, record_type} <- [
            {Article, :image, "article"},
            {Article, :files, "article"},
            {MultipartEtagPost, :cover_image, "multipart_etag_post"}
          ] do
        rel = Ash.Resource.Info.relationship(resource, name)
        assert length(rel.filters) == 3
        assert rel.no_attributes?
        assert rel.source_attribute == :id
        assert inspect(rel.filter) =~ ~s(record_type == "#{record_type}")
        assert inspect(rel.filter) =~ ~r/record_id == type\(parent\(.*:id.*\), +:string\)/

        assert inspect(rel.filter) =~ ~s(name == "#{name}")
      end
    end

    test "belongs_to_resource mode filters on name only" do
      for {resource, name} <- [
            {AshStorage.Test.Post, :cover_image},
            {AshStorage.Test.Post, :documents}
          ] do
        rel = Ash.Resource.Info.relationship(resource, name)
        assert length(rel.filters) == 1
        assert inspect(rel.filter) == ~s(name == "#{name}")
      end
    end

    test "keeps the sort option" do
      assert Ash.Resource.Info.relationship(Article, :files).sort == [blob_id: :asc]
    end
  end

  describe "two hosts sharing an attachment resource, with equal ids" do
    test "has_one: a file of one host is not loaded for the other", %{
      article: article,
      profile: profile
    } do
      {:ok, %{blob: blob}} =
        Operations.attach(profile, :image, "profile's", text(filename: "p.txt"))

      article = Ash.load!(article, [:image_url, image: :blob])
      assert article.image == nil
      assert article.image_url == nil

      profile = Ash.load!(profile, [:image_url, image: :blob])
      assert profile.image.blob.id == blob.id
      assert profile.image_url == "http://test.local/profile/#{blob.key}"
    end

    test "has_one: each host loads its own file", %{article: article, profile: profile} do
      {:ok, %{blob: a_blob}} = Operations.attach(article, :image, "a", text(filename: "a.txt"))
      {:ok, %{blob: p_blob}} = Operations.attach(profile, :image, "p", text(filename: "p.txt"))

      assert Ash.load!(article, image: :blob).image.blob.id == a_blob.id
      assert Ash.load!(profile, image: :blob).image.blob.id == p_blob.id
      assert Ash.load!(article, :image_url).image_url == "http://test.local/article/#{a_blob.key}"
      assert Ash.load!(profile, :image_url).image_url == "http://test.local/profile/#{p_blob.key}"
    end

    test "has_many: files and urls stay with their host", %{article: article, profile: profile} do
      {:ok, %{blob: a1}} = Operations.attach(article, :files, "a1", text(filename: "a1.txt"))
      {:ok, %{blob: p1}} = Operations.attach(profile, :files, "p1", text(filename: "p1.txt"))
      {:ok, %{blob: p2}} = Operations.attach(profile, :files, "p2", text(filename: "p2.txt"))

      article = Ash.load!(article, [:files_urls, :files_count, files: :blob])
      assert Enum.map(article.files, & &1.blob_id) == [a1.id]
      assert article.files_urls == ["http://test.local/article/#{a1.key}"]
      assert article.files_count == 1

      profile = Ash.load!(profile, [:files_urls, :files_count, files: :blob])
      assert Enum.map(profile.files, & &1.blob_id) == Enum.sort([p1.id, p2.id])
      assert length(profile.files_urls) == 2
      assert profile.files_count == 2
    end

    test "variant urls do not reach the other host's file", %{article: article, profile: profile} do
      {:ok, %{blob: blob}} =
        Operations.attach(profile, :image, "profile's", text(filename: "p.txt"))

      {:ok, _} = Operations.attach(profile, :files, "profile's", text(filename: "f.txt"))

      # the file's variant exists, and the other host does not reach it
      assert [_] = Ash.load!(blob, :variants).variants

      article = Ash.load!(article, [:image_uppercase_url, :files_uppercase_urls])
      assert article.image_uppercase_url == nil
      assert article.files_uppercase_urls == []

      profile = Ash.load!(profile, [:image_uppercase_url, :files_uppercase_urls])
      assert is_binary(profile.image_uppercase_url)
      assert [url] = profile.files_uppercase_urls
      assert is_binary(url)
    end

    test "filtering through the relationship", %{id: id, profile: profile} do
      {:ok, _} = Operations.attach(profile, :image, "profile's", text(filename: "p.txt"))

      assert [] = Article |> Ash.Query.filter(id == ^id and exists(image, true)) |> Ash.read!()
      assert [_] = Profile |> Ash.Query.filter(id == ^id and exists(image, true)) |> Ash.read!()
    end

    test "the attachment url calculation still resolves the host", %{profile: profile} do
      {:ok, %{blob: blob}} = Operations.attach(profile, :image, "p", text(filename: "p.txt"))
      profile = Ash.load!(profile, image: [:url])
      assert profile.image.url == "http://test.local/profile/#{blob.key}"
    end

    # The calculation finds each row's host from its record type
    test "the attachment url of rows of two hosts, read together", %{
      article: article,
      profile: profile
    } do
      {:ok, %{blob: a_blob}} = Operations.attach(article, :image, "a", text(filename: "a.txt"))
      {:ok, %{blob: p_blob}} = Operations.attach(profile, :image, "p", text(filename: "p.txt"))

      urls =
        Attachment
        |> Ash.Query.filter(blob_id in ^[a_blob.id, p_blob.id])
        |> Ash.read!(load: :url)
        |> Map.new(&{&1.record_type, &1.url})

      assert urls == %{
               "article" => "http://test.local/article/#{a_blob.key}",
               "profile" => "http://test.local/profile/#{p_blob.key}"
             }
    end

    test "purging one host's file leaves the other's", %{article: article, profile: profile} do
      {:ok, %{blob: a_blob}} = Operations.attach(article, :image, "a", text(filename: "a.txt"))
      {:ok, _} = Operations.attach(profile, :image, "p", text(filename: "p.txt"))

      {:ok, _} = Operations.purge(profile, :image)

      assert Ash.load!(profile, :image).image == nil
      assert Ash.load!(article, image: :blob).image.blob.id == a_blob.id
    end
  end

  describe "existing support resources (the reported case)" do
    test "StatefulPost does not load MultipartEtagPost's cover_image" do
      id = Ash.UUID.generate()
      post = Ash.Seed.seed!(StatefulPost, %{id: id, title: "a"})
      other = Ash.Seed.seed!(MultipartEtagPost, %{id: id, title: "b"})

      {:ok, %{blob: blob}} = Operations.attach(other, :cover_image, "other's", filename: "o.txt")

      post = Ash.load!(post, [:cover_image_url, cover_image: :blob])
      assert post.cover_image == nil
      assert post.cover_image_url == nil

      other = Ash.load!(other, [:cover_image_url, cover_image: :blob])
      assert other.cover_image.record_type == "multipart_etag_post"
      assert other.cover_image.blob.id == blob.id
      assert is_binary(other.cover_image_url)
    end
  end

  describe "rows stored under another record_type or name" do
    test "are not loaded", %{article: article} do
      {:ok, %{blob: blob}} = Operations.attach(article, :image, "a", text(filename: "a.txt"))
      [attachment] = Ash.read!(Attachment |> Ash.Query.filter(blob_id == ^blob.id))

      stale = Ash.Seed.update!(attachment, %{record_type: "renamed_article"})

      loaded = Ash.load!(article, [:image, :image_url])
      assert loaded.image == nil
      assert loaded.image_url == nil

      Ash.Seed.update!(stale, %{record_type: "article"})
      assert Ash.load!(article, :image).image.id == attachment.id
    end

    test "have no url when read from the attachment resource", %{article: article} do
      {:ok, %{blob: blob}} = Operations.attach(article, :image, "a", text(filename: "a.txt"))
      [attachment] = Ash.read!(Attachment |> Ash.Query.filter(blob_id == ^blob.id))
      Ash.Seed.update!(attachment, %{record_type: "renamed_article"})

      assert [%{url: nil}] =
               Attachment |> Ash.Query.filter(blob_id == ^blob.id) |> Ash.read!(load: :url)
    end

    test "under a name the host does not declare have no url", %{article: article} do
      {:ok, %{blob: blob}} = Operations.attach(article, :image, "a", text(filename: "a.txt"))
      [attachment] = Ash.read!(Attachment |> Ash.Query.filter(blob_id == ^blob.id))
      Ash.Seed.update!(attachment, %{name: "removed_attachment"})

      assert [%{url: nil}] =
               Attachment |> Ash.Query.filter(blob_id == ^blob.id) |> Ash.read!(load: :url)
    end
  end
end
