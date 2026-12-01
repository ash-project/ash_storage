AshStorage.Service.Test.start()

exclude = [:s3_integration, :azure_integration]

# The repo starts whether or not the database answers, so ask it something
# before relying on it. Without a database, the tests tagged :postgres are
# excluded and Oban, which needs the repo, is not started. The connection
# errors of a failed attempt are not logged.
level = Logger.level()
Logger.configure(level: :none)

database? =
  case AshStorage.TestRepo.start_link() do
    {:ok, _} ->
      try do
        Ecto.Adapters.SQL.query!(AshStorage.TestRepo, "SELECT 1", [])
        true
      rescue
        _ ->
          AshStorage.TestRepo.stop()
          false
      end

    _ ->
      false
  end

Logger.configure(level: level)

exclude =
  cond do
    database? ->
      Ecto.Adapters.SQL.Sandbox.mode(AshStorage.TestRepo, :manual)
      Oban.start_link(Application.get_env(:ash_storage, :oban, []))
      exclude

    # CI runs every test: a database it cannot reach is a broken run
    System.get_env("CI") == "true" ->
      raise "the Postgres test database did not answer; check the " <>
              "AshStorage.TestRepo configuration in config/test.exs"

    true ->
      IO.puts(:stderr, "Postgres did not answer; the tests tagged :postgres are excluded")
      [:postgres | exclude]
  end

ExUnit.start(exclude: exclude, capture_log: true)
