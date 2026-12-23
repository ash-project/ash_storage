defmodule AshStorage.VariantUrlsPgTest do
  # What loading variant URLs asks of the database: nothing more than the
  # attachment's URL where the URLs point at the application, one read of the
  # variant rows for all records where they point at the service, and never
  # a write
  use AshStorage.RepoCase, async: false

  alias AshStorage.Operations

  use AshStorage.Test.StorageResources,
    data_layer: :postgres,
    host: AshStorage.VariantUrlsPgTest.Post,
    base_url: "/blobs"

  defmodule Post do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: AshPostgres.DataLayer,
      extensions: [AshStorage]

    postgres do
      table "posts"
      repo(AshStorage.TestRepo)
    end

    storage do
      service(:test)
      blob_resource(AshStorage.VariantUrlsPgTest.Blob)
      attachment_resource(AshStorage.VariantUrlsPgTest.Attachment)

      has_one_attached :cover do
        serve_through(:app)
        variant(:upper, AshStorage.Test.UppercaseVariant)
      end

      has_many_attached :photos do
        variant(:upper, AshStorage.Test.UppercaseVariant, generate: :eager)
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:title]]
    end
  end

  defp posts!(count) do
    for _ <- 1..count do
      post = Ash.create!(Post, %{title: "urls"})

      for name <- [:cover, :photos, :photos] do
        {:ok, _} =
          Operations.attach(post, name, "hi", filename: "h.txt", content_type: "text/plain")
      end

      Ash.get!(Post, post.id)
    end
  end

  # The statements `fun` sends to the database
  defp statements(fun) do
    handler = "variant-urls-pg-test-#{System.unique_integer()}"
    test = self()

    :telemetry.attach(
      handler,
      [:ash_storage, :test_repo, :query],
      fn _event, _measurements, metadata, _ -> send(test, {:statement, metadata.query}) end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    collect([])
  end

  defp collect(acc) do
    receive do
      {:statement, query} -> collect([query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp writes(statements),
    do: Enum.filter(statements, &String.match?(&1, ~r/^\s*(INSERT|UPDATE|DELETE)/i))

  for count <- [1, 5] do
    test "a variant's route URL reads no more than the attachment's URL (#{count} records)" do
      posts = posts!(unquote(count))

      urls = statements(fn -> Ash.load!(posts, [:cover_url]) end)
      variants = statements(fn -> Ash.load!(posts, [:cover_upper_url]) end)

      assert length(variants) == length(urls)
      assert writes(variants) == []
      assert Enum.all?(Ash.load!(posts, :cover_upper_url), &is_binary(&1.cover_upper_url))
    end

    test "service URLs of variants read the variant rows once for all records (#{count} records)" do
      posts = posts!(unquote(count))

      urls = statements(fn -> Ash.load!(posts, [:photos_urls]) end)
      variants = statements(fn -> Ash.load!(posts, [:photos_upper_urls]) end)

      assert length(variants) == length(urls) + 1
      assert writes(variants) == []

      for post <- Ash.load!(posts, :photos_upper_urls) do
        assert [_, _] = post.photos_upper_urls
        assert Enum.all?(post.photos_upper_urls, &String.starts_with?(&1, "http://test.local/"))
      end
    end
  end
end
