defmodule AshStorage.AuthorizationGuideTest do
  # The code of the "Authorization and multitenancy" guide, compiled from the
  # guide itself and exercised, so its recommendations are known to work.
  use AshStorage.RepoCase, async: false

  import AshStorage.Test.Helpers, only: [drain: 2, source: 1]

  require Ash.Query

  alias AshStorage.Operations
  alias AshStorage.Service.Test, as: Store

  @guide Path.expand("../../documentation/topics/authorization.md", __DIR__)
  @external_resource @guide

  @blocks ~r/```elixir\n(.*?)```/s
          |> Regex.scan(File.read!(@guide), capture: :all_but_first)
          |> List.flatten()

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered? true
    end
  end

  # The secret the guide's blob resource reads
  defmodule Secrets do
    @moduledoc false
    def blob_signing_secret, do: AshStorage.Test.Helpers.signing_secret()
  end

  # The analyzer the guide's host resource names
  defmodule ImageDimensions do
    @moduledoc false
    @behaviour AshStorage.Analyzer

    @impl true
    def accept?("image/" <> _), do: true
    def accept?(_), do: false

    @impl true
    def analyze(path, _opts), do: {:ok, %{"width" => File.stat!(path).size}}
  end

  # The guide's modules under this module's name, on ETS and the test service
  # instead of Postgres and the Disk service
  @source @blocks
          |> Enum.join("\n")
          |> then(&Regex.replace(~r/\n  postgres do\n.*?\n  end\n/s, &1, "\n"))
          |> String.replace("data_layer: AshPostgres.DataLayer", "data_layer: Ash.DataLayer.Ets")
          |> String.replace(
            ~s({AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}),
            "{AshStorage.Service.Test, []}"
          )
          |> String.replace("MyApp.", "#{inspect(__MODULE__)}.")

  Code.compile_string(@source)

  alias __MODULE__.{Post, StorageAttachment, StorageBlob, Uploads}

  @author %{id: "author"}
  @reader %{id: "reader"}

  setup do
    %{post: Ash.create!(Post, %{title: "guide", author_id: @author.id}, actor: @author)}
  end

  test "every code block of the guide is compiled" do
    assert length(@blocks) == 4
    refute @source =~ "MyApp"
    refute @source =~ "AshPostgres"
    refute @source =~ "Service.Disk"
  end

  test "the author attaches and replaces the file, nobody else may", %{post: post} do
    {:ok, _} = Operations.attach(post, :cover_image, "one", filename: "a.txt", actor: @author)

    {:ok, %{blob: blob}} =
      Operations.attach(post, :cover_image, "two", filename: "b.txt", actor: @author)

    assert {:error, %Ash.Error.Forbidden{}} =
             Operations.attach(post, :cover_image, "x", filename: "c.txt", actor: @reader)

    # the guide's tables are not private to the test, so other tests' rows are there too
    assert [_] =
             StorageAttachment
             |> Ash.Query.filter(post_id == ^post.id)
             |> Ash.read!(authorize?: false)

    assert Ash.load!(post, [cover_image: :blob], actor: @reader).cover_image.blob.id == blob.id
  end

  test "readers get the file and its URL through the post, not the rows", %{post: post} do
    {:ok, _} = Operations.attach(post, :cover_image, "one", filename: "a.txt", actor: @author)

    for reader <- [@reader, nil] do
      loaded = Ash.load!(post, [:cover_image_url, cover_image: :blob], actor: reader)
      assert "http://test.local/storage/" <> _ = loaded.cover_image_url
      assert loaded.cover_image.blob.filename == "a.txt"
    end

    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(StorageBlob, actor: @reader)
    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(StorageAttachment, actor: @reader)
  end

  test "the analyzer job records its result on the blob", %{post: post} do
    {:ok, %{blob: blob}} =
      Operations.attach(post, :cover_image, "12345",
        filename: "a.png",
        content_type: "image/png",
        actor: @author
      )

    assert %{success: 1, failure: 0} = drain(StorageBlob, :run_pending_analyzers)

    blob = Ash.get!(StorageBlob, blob.id, authorize?: false)
    assert blob.ash_storage["analyzers"]["image_dimensions"]["status"] == "complete"
    assert blob.analysis["image_dimensions"]["width"] == 5
  end

  test "a direct upload is prepared for whoever may attach it", %{post: post} do
    assert {:error, :forbidden} = Uploads.prepare_cover_image(post, @reader, "d.txt", 5)

    assert {:ok, %{signed_blob_id: signed_id} = upload} =
             Uploads.prepare_cover_image(post, @author, "d.txt", 5)

    blob = AshStorage.Test.Helpers.prepared_blob!(upload, StorageBlob)

    {:ok, _} = Store.upload(blob.key, source("direct"), AshStorage.Service.Context.new([]))

    post
    |> Ash.Changeset.for_update(:set_cover_image, %{cover_image_signed_id: signed_id},
      actor: @author
    )
    |> Ash.update!()

    assert Ash.load!(post, [cover_image: :blob], actor: @reader).cover_image.blob.id == blob.id
  end
end
