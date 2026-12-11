defmodule AshStorage.ServicesUpgradePgTest do
  # Runs the statements "A blob's row names its service" in the migration
  # guide prints, as printed, on a table of the shape rows had before, and
  # its snippet for Mnesia on a blob resource over Mnesia
  use AshStorage.RepoCase, async: false

  defmodule MnesiaBlob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Mnesia,
      extensions: [AshStorage.BlobResource]

    mnesia do
      table :ash_storage_services_upgrade_blobs
    end

    blob do
    end

    services do
      service :local, {AshStorage.Service.Test, []}
    end

    attributes do
      uuid_primary_key :id
    end
  end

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

  @executes ~r/execute\("""\n(.*?)"""\)/s
            |> Regex.scan(@section, capture: :all_but_first)
            |> List.flatten()

  {updates, [guard]} = Enum.split_with(@executes, &String.starts_with?(&1, "UPDATE"))
  @updates updates
  @guard guard

  @mnesia_snippet ~r/\*\*Without SQL\.\*\*.*?```elixir\n(.*?)```/s
                  |> Regex.run(@section, capture: :all_but_first)
                  |> hd()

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
      record_type text NOT NULL DEFAULT 'post',
      name text NOT NULL,
      blob_id uuid NOT NULL
    )
    """)

    sql!("CREATE UNIQUE INDEX ON storage_blobs (service_name, key)")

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

    # A page's documents on a third Mirror: the same attachment name as the
    # posts', on another host
    page_document = insert_blob!("mirror/page-document", nil)
    attach!("documents", page_document, "page")

    # A stored blob whose attach failed, and its pending variant row
    orphan = insert_blob!("mirror/orphan", nil)
    insert_blob!("mirror/orphan-variant", orphan)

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

  defp attach!(name, blob_id, record_type \\ "post") do
    sql!(
      "INSERT INTO storage_attachments (record_type, name, blob_id) VALUES ($1, $2, $3)",
      [record_type, name, blob_id]
    )
  end

  defp sql!(statement, params \\ []),
    do: Ecto.Adapters.SQL.query!(AshStorage.TestRepo, statement, params)

  defp names do
    sql!("SELECT service_name, service_opts FROM storage_blobs ORDER BY key").rows
  end

  test "the guide prints queries, UPDATEs and a guard, all before the removal" do
    assert [by_options, by_attachment, names] = @queries
    assert by_options =~ "GROUP BY service_name, service_opts"
    assert by_attachment =~ "GROUP BY b.service_name, a.record_type, a.name"
    assert names =~ "SELECT DISTINCT service_name"
    assert length(@updates) == 4
    assert @guard =~ "RAISE EXCEPTION"

    [before_removal, _] = String.split(@section, "alter table(:storage_blobs)")
    assert Enum.all?(@executes, &String.contains?(before_removal, &1))
  end

  test "the query lists each module and options once, with the number of rows" do
    assert %{rows: rows} = sql!(Enum.at(@queries, 0))

    # by the number of rows; lines with as many rows come in either order
    assert Enum.map(rows, &List.last/1) == [6, 3, 2, 1]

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
               [@mirror, %{}, 6]
             ])
  end

  test "the second query splits a line without options by host and attachment" do
    assert %{rows: rows} = sql!(Enum.at(@queries, 1))

    assert [[@mirror, "post", "documents", 2] | rest] = rows
    assert Enum.sort(rest) == [[@mirror, "page", "documents", 1], [@mirror, "post", "avatars", 1]]
  end

  test "each UPDATE moves the rows of its line, and no other" do
    [primary, local, documents, unattached] = @updates

    assert %{num_rows: 3} = sql!(primary)
    assert %{num_rows: 1} = sql!(local)
    assert %{num_rows: 2} = sql!(documents)
    # the blob no attachment holds, and its variant row
    assert %{num_rows: 2} = sql!(unattached)

    assert Enum.frequencies_by(names(), &hd/1) == %{
             "primary" => 3,
             "local" => 1,
             "mirrored_documents" => 4,
             "Elixir.AshStorage.Service.S3" => 2,
             @mirror => 2
           }

    # the other bucket keeps its module until the UPDATE for it
    assert ["Elixir.AshStorage.Service.S3", %{"bucket" => "acme-archive"} = _] =
             Enum.find(names(), &(hd(&1) == "Elixir.AshStorage.Service.S3"))

    # and so do the other Mirrors, the page's documents among them
    assert %{rows: [["mirror/avatar"], ["mirror/page-document"]]} =
             sql!("SELECT key FROM storage_blobs WHERE service_name = $1 ORDER BY key", [@mirror])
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

  test "the guard refuses while a row names a module, and passes once none does" do
    for update <- @updates, do: sql!(update)

    assert_raise Postgrex.Error, ~r/some blobs still name a module/, fn ->
      sql!(@guard)
    end

    sql!("""
    UPDATE storage_blobs SET service_name = 'archive'
    WHERE service_name = 'Elixir.AshStorage.Service.S3'
    """)

    sql!("""
    UPDATE storage_blobs SET service_name = 'mirrored'
    WHERE service_name = 'Elixir.AshStorage.Service.Mirror'
    """)

    assert %{} = sql!(@guard)
  end

  test "the list of names shows a name that the guard lets pass" do
    for update <- @updates, do: sql!(update)

    sql!("""
    UPDATE storage_blobs SET service_name = 'archvie'
    WHERE service_name IN ('Elixir.AshStorage.Service.S3', 'Elixir.AshStorage.Service.Mirror')
    """)

    assert %{} = sql!(@guard)

    assert %{rows: rows} = sql!(Enum.at(@queries, 2))
    assert rows == [["archvie"], ["local"], ["mirrored_documents"], ["primary"]]
  end

  test "two lines that held different files under one key cannot share a name" do
    sql!(
      "INSERT INTO storage_blobs (key, service_name, service_opts) VALUES ($1, $2, $3)",
      ["shared", "Elixir.AshStorage.Service.S3", %{"bucket" => "acme", "region" => "eu-west-1"}]
    )

    sql!(
      "INSERT INTO storage_blobs (key, service_name, service_opts) VALUES ($1, $2, $3)",
      ["shared", "Elixir.AshStorage.Service.Disk", %{"root" => "priv/storage"}]
    )

    [primary | _] = @updates
    sql!(primary)

    assert_raise Postgrex.Error, ~r/unique_violation|duplicate key/, fn ->
      sql!("""
      UPDATE storage_blobs SET service_name = 'primary'
      WHERE service_name = 'Elixir.AshStorage.Service.Disk'
      """)
    end
  end

  describe "the snippet for Mnesia" do
    setup do
      dir =
        Path.join(System.tmp_dir!(), "ash_storage_mnesia_#{System.unique_integer([:positive])}")

      Application.put_env(:mnesia, :dir, String.to_charlist(dir))
      Ash.DataLayer.Mnesia.start(AshStorage.Test.OpenDomain, [MnesiaBlob])

      on_exit(fn ->
        :mnesia.stop()
        Application.delete_env(:mnesia, :dir)
        File.rm_rf!(dir)
      end)
    end

    test "rewrites the rows of a mapped module, and leaves the others" do
      seed = fn module ->
        Ash.Seed.seed!(MnesiaBlob, %{
          key: AshStorage.generate_key(),
          filename: "f",
          service_name: module
        })
      end

      disk = seed.("Elixir.AshStorage.Service.Disk")
      s3 = seed.("Elixir.AshStorage.Service.S3")

      # the module the guide names stands for this blob resource
      snippet = String.replace(@mnesia_snippet, "MyApp.Storage.Blob", inspect(MnesiaBlob))
      Code.eval_string(snippet)

      read = fn blob ->
        Ash.get!(MnesiaBlob, blob.id, action: :read_blobs, authorize?: false).service_name
      end

      assert read.(disk) == "local"
      assert read.(s3) == "Elixir.AshStorage.Service.S3"

      disk = Ash.get!(MnesiaBlob, disk.id, action: :read_blobs, authorize?: false)

      assert {:ok, {AshStorage.Service.Test, _}} =
               AshStorage.Pipeline.Service.for_blob(disk, %AshStorage.Pipeline.Scope{})
    end
  end
end
