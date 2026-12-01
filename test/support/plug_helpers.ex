defmodule AshStorage.Test.PlugHelpers do
  @moduledoc false
  # Helpers for the serving plugs' tests

  @doc "The response header `name`, or `nil`; a header sent twice fails the match."
  def header(conn, name) do
    case Plug.Conn.get_resp_header(conn, name) do
      [value] -> value
      [] -> nil
    end
  end
end
