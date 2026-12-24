defmodule AshStorage.Test.Locks do
  @moduledoc false
  # What Postgres says of the locks that connections wait for, for tests in
  # which one process holds a row's lock and another must wait for it. The
  # connections are outside the sandbox.

  import ExUnit.Assertions, only: [flunk: 1]

  alias AshStorage.TestRepo
  alias Ecto.Adapters.SQL.Sandbox

  @timeout 5_000
  @poll 10

  @doc "The Postgres backend of the calling process's connection, inside its transaction."
  def backend_pid do
    %{rows: [[pid]]} = TestRepo.query!("SELECT pg_backend_pid()")
    pid
  end

  @doc """
  Returns the backend that waits for a lock the backend `holder` holds, as soon
  as there is one, and fails the test when there is none within 5 seconds.
  """
  def await_blocked_by(holder) do
    Sandbox.unboxed_run(TestRepo, fn ->
      poll(holder, System.monotonic_time(:millisecond) + @timeout)
    end)
  end

  defp poll(holder, deadline) do
    %{rows: rows} =
      TestRepo.query!(
        "SELECT pid FROM pg_stat_activity WHERE $1 = ANY(pg_blocking_pids(pid))",
        [holder]
      )

    case rows do
      [[waiter] | _] ->
        waiter

      [] ->
        if System.monotonic_time(:millisecond) > deadline,
          do: flunk("no backend waited for a lock of backend #{holder} within #{@timeout} ms")

        Process.sleep(@poll)
        poll(holder, deadline)
    end
  end
end
