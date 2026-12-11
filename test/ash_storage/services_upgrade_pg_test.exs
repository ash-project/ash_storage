defmodule AshStorage.ServicesUpgradePgTest do
  # Runs the statements "A blob's row names its service" in the migration
  # guide prints, as printed, on a table of the shape rows had before
  use AshStorage.RepoCase, async: true

  @guide Path.expand("../../documentation/topics/migrating-to-1.0.md", __DIR__)
  @external_resource @guide

  @section @guide
           |> File.read!()
           |> String.split("\n## A blob's row names its service\n")
           |> Enum.at(1)
           |> String.split("\n## ")
           |> hd()

  # The SQL blocks of the section, and the statements its `execute/1` calls run
  @queries @section
           |> then(&Regex.scan(~r/```sql\n(.*?)```/s, &1, capture: :all_but_first))
           |> List.flatten()

  @updates ~r/execute\("""\n(.*?)"""\)/s
           |> Regex.scan(@section, capture: :all_but_first)
           |> List.flatten()

  @rows [
    {"Elixir.AshStorage.Service.S3", %{"bucket" => "acme", "region" => "eu-west-1"}, 3},
    {"Elixir.AshStorage.Service.S3", %{"bucket" => "acme-archive", "region" => "eu-west-1"}, 2},
    {"Elixir.AshStorage.Service.Disk", %{"root" => "priv/storage"}, 1}
  ]

  @mirror "Elixir.AshStorage.Service.Mirror"

  setup do
    sql!("""
    CREATE TEMPORARY TABLE storage_blobs (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      key text NOT NULL,
      service_name text NOT NULL,
      service_opts jsonb DEFAULT '{}'::jsonb,
      variant_of_blob_id uuid
    )
    """)

    sql!("""
    CREATE TEMPORARY TABLE storage_attachments (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      name text NOT NULL,
      blob_id uuid NOT NULL
    )
    """)

    for {module, opts, count} <- @rows, n <- 1..count do
      sql!(
        "INSERT INTO storage_blobs (key, service_name, service_opts) VALUES ($1, $2, $3)",
        ["#{module}/#{opts["bucket"]}/#{n}", module, opts]
      )
    end

    # Two Mirrors, which their rows do not tell apart: a document with a
    # variant behind one, an avatar behind the other
    document = insert_blob!("mirror/document", nil)
    insert_blob!("mirror/document-variant", document)
    avatar = insert_blob!("mirror/avatar", nil)
    attach!("documents", document)
    attach!("avatars", avatar)

    :ok
  end

  defp insert_blob!(key, variant_of) do
    %{rows: [[id]]} =
      sql!(
        "INSERT INTO storage_blobs (key, service_name, variant_of_blob_id) " <>
          "VALUES ($1, $2, $3) RETURNING id",
        [key, @mirror, variant_of]
      )

    id
  end

  defp attach!(name, blob_id),
    do: sql!("INSERT INTO storage_attachments (name, blob_id) VALUES ($1, $2)", [name, blob_id])

  defp sql!(statement, params \\ []),
    do: Ecto.Adapters.SQL.query!(AshStorage.TestRepo, statement, params)

  defp names do
    sql!("SELECT service_name, service_opts FROM storage_blobs ORDER BY key").rows
  end

  test "the guide prints two queries and three UPDATEs" do
    assert [by_options, by_attachment] = @queries
    assert by_options =~ "GROUP BY service_name, service_opts"
    assert by_attachment =~ "GROUP BY b.service_name, a.name"
    assert length(@updates) == 3
  end

  test "the query lists each module and options once, with the number of rows" do
    assert %{rows: rows} = sql!(Enum.at(@queries, 0))

    # by the number of rows; lines with as many rows come in either order
    assert Enum.map(rows, &List.last/1) == [3, 3, 2, 1]

    assert Enum.sort(rows) ==
             Enum.sort([
               [
                 "Elixir.AshStorage.Service.S3",
                 %{"bucket" => "acme", "region" => "eu-west-1"},
                 3
               ],
               [
                 "Elixir.AshStorage.Service.S3",
                 %{"bucket" => "acme-archive", "region" => "eu-west-1"},
                 2
               ],
               ["Elixir.AshStorage.Service.Disk", %{"root" => "priv/storage"}, 1],
               [@mirror, %{}, 3]
             ])
  end

  test "the second query splits a line without options by attachment" do
    assert %{rows: rows} = sql!(Enum.at(@queries, 1))
    assert rows == [[@mirror, "documents", 2], [@mirror, "avatars", 1]]
  end

  test "each UPDATE moves the rows of its line, and no other" do
    [primary, local, documents] = @updates

    assert %{num_rows: 3} = sql!(primary)
    assert %{num_rows: 1} = sql!(local)
    assert %{num_rows: 2} = sql!(documents)

    assert Enum.frequencies_by(names(), &hd/1) == %{
             "primary" => 3,
             "local" => 1,
             "mirrored_documents" => 2,
             "Elixir.AshStorage.Service.S3" => 2,
             @mirror => 1
           }

    # the other bucket keeps its module until the UPDATE for it
    assert ["Elixir.AshStorage.Service.S3", %{"bucket" => "acme-archive"} = _] =
             Enum.find(names(), &(hd(&1) == "Elixir.AshStorage.Service.S3"))

    # and so does the other Mirror
    assert %{rows: [["mirror/avatar"]]} =
             sql!("SELECT key FROM storage_blobs WHERE service_name = $1", [@mirror])
  end

  test "an UPDATE run again changes nothing" do
    for update <- @updates, do: sql!(update)
    assert Enum.all?(@updates, &(sql!(&1).num_rows == 0))
  end

  test "the match on part of the options the guide suggests picks that bucket only" do
    [match] = Regex.run(~r/`(service_opts @> '[^`]*')`/, @section, capture: :all_but_first)

    assert %{num_rows: 3} =
             sql!("""
             UPDATE storage_blobs SET service_name = 'primary'
             WHERE service_name = 'Elixir.AshStorage.Service.S3' AND #{match}
             """)
  end
end
