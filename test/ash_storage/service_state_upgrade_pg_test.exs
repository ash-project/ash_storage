defmodule AshStorage.ServiceStateUpgradePgTest do
  # Runs the statement "What a service keeps per blob" in the migration guide
  # prints, as printed, on a table of the shape rows have once they name
  # their service
  use AshStorage.RepoCase, async: false

  @guide Path.expand("../../documentation/topics/migrating-to-1.0.md", __DIR__)
  @external_resource @guide

  [update] =
    @guide
    |> File.read!()
    |> String.split("\n### What a service keeps per blob\n")
    |> Enum.at(1)
    |> String.split(~r/\n##+ /)
    |> hd()
    |> then(&Regex.scan(~r/```sql\n(.*?)```/s, &1, capture: :all_but_first))
    |> List.flatten()

  @update update

  setup do
    sql!("""
    CREATE TEMPORARY TABLE storage_blobs (
      key text PRIMARY KEY,
      service_name text NOT NULL,
      metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
      ash_storage jsonb
    )
    """)

    for {key, service_name, metadata, ash_storage} <- [
          {"fresh", "encrypted", %{"key_id" => "k1", "caption" => "hi"}, nil},
          {"analyzed", "encrypted", %{"key_id" => "k2"},
           %{"v" => 1, "analyzers" => %{"file_info" => %{"status" => "complete"}}}},
          {"without", "encrypted", %{"caption" => "no key"}, %{"v" => 1}},
          {"other", "local", %{"key_id" => "not-a-key"}, nil}
        ] do
      sql!(
        "INSERT INTO storage_blobs (key, service_name, metadata, ash_storage) " <>
          "VALUES ($1, $2, $3, $4)",
        [key, service_name, metadata, ash_storage]
      )
    end

    :ok
  end

  defp sql!(statement, params \\ []),
    do: Ecto.Adapters.SQL.query!(AshStorage.TestRepo, statement, params)

  defp rows do
    sql!("SELECT key, metadata, ash_storage FROM storage_blobs ORDER BY key").rows
    |> Map.new(fn [key, metadata, ash_storage] -> {key, {metadata, ash_storage}} end)
  end

  test "moves the value into the state of the service's rows that hold it, and no others" do
    assert %{num_rows: 2} = sql!(@update)

    assert rows() == %{
             "fresh" => {%{"caption" => "hi"}, %{"v" => 1, "service" => %{"key_id" => "k1"}}},
             "analyzed" =>
               {%{},
                %{
                  "v" => 1,
                  "analyzers" => %{"file_info" => %{"status" => "complete"}},
                  "service" => %{"key_id" => "k2"}
                }},
             "without" => {%{"caption" => "no key"}, %{"v" => 1}},
             "other" => {%{"key_id" => "not-a-key"}, nil}
           }
  end

  test "run again, it changes nothing" do
    sql!(@update)
    before = rows()

    assert %{num_rows: 0} = sql!(@update)
    assert rows() == before
  end

  test "the state it writes is what the service reads back" do
    sql!(@update)
    {_metadata, ash_storage} = rows()["fresh"]

    assert AshStorage.Pipeline.State.service(ash_storage) == %{"key_id" => "k1"}
  end
end
