defmodule AshStorage.AnalyzersGuideTest do
  # The code of the "Analyzers" guide's section on using results on the host
  # record, compiled from the guide itself and run on Postgres, so that what
  # it shows is known to work.
  use AshStorage.RepoCase, async: false

  import AshStorage.Test.Helpers, only: [drain: 2, tmp_path: 1]

  require Ash.Query

  alias AshStorage.Operations

  @guide Path.expand("../../documentation/topics/analyzers.md", __DIR__)
  @external_resource @guide

  @section @guide
           |> File.read!()
           |> String.split("## Using results on the host record")
           |> Enum.at(1)
           |> String.split("\n## ")
           |> hd()

  @blocks ~r/```elixir\n(.*?)```/s
          |> Regex.scan(@section, capture: :all_but_first)
          |> List.flatten()

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered? true
    end
  end

  # The guide's modules under this module's name, on the test service. The
  # host compiles last: it checks the blob resource's triggers.
  @source @blocks
          |> Enum.sort_by(&String.starts_with?(&1, "defmodule MyApp.Post do"))
          |> Enum.join("\n")
          |> String.replace("MyApp.Repo", "AshStorage.TestRepo")
          |> String.replace(
            ~s({AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}),
            "{AshStorage.Service.Test, []}"
          )
          |> String.replace("MyApp.", "#{inspect(__MODULE__)}.")

  Code.compile_string(@source)

  alias __MODULE__.{Post, StorageBlob}

  test "every code block of the section is compiled" do
    assert length(@blocks) == 5
    refute @source =~ "MyApp"
    refute @source =~ "Service.Disk"
  end

  test "the calculation reads the result from the blob, and filters in SQL" do
    post = Ash.create!(Post, %{title: "calculated"})
    other = Ash.create!(Post, %{title: "other"})

    {:ok, _} = Operations.attach(post, :report, "one\ntwo\nthree\n", filename: "r.txt")
    {:ok, _} = Operations.attach(other, :report, "one\n", filename: "o.txt")

    assert Ash.load!(post, :report_lines).report_lines == 3

    assert [%{id: id}] = Post |> Ash.Query.filter(report_lines > 2) |> Ash.read!()
    assert id == post.id

    for {order, ids} <- [desc: [post.id, other.id], asc: [other.id, post.id]] do
      assert Post |> Ash.Query.sort(report_lines: order) |> Ash.read!() |> Enum.map(& &1.id) ==
               ids
    end
  end

  test "the attaching action sets the column in the same write" do
    path = tmp_path("ash_storage_analyzers_guide.txt")
    File.write!(path, "a\nb\n")

    post =
      Post
      |> Ash.create!(%{title: "eager"})
      |> Ash.Changeset.for_update(:set_report, %{report: Ash.Type.File.from_path(path)})
      |> Ash.update!()

    assert post.line_count == 2
    assert Ash.get!(Post, post.id).line_count == 2
  end

  test "the notifier sets the column when the background analyzer completes" do
    post = Ash.create!(Post, %{title: "background"})

    {:ok, _} = Operations.attach(post, :transcript, "a\nb\nc\nd\n", filename: "t.txt")
    assert Ash.get!(Post, post.id).line_count == nil

    assert %{success: 1, failure: 0} = drain(StorageBlob, :run_pending_analyzers)
    assert Ash.get!(Post, post.id).line_count == 4
  end
end
