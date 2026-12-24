defmodule AshStorage.Plug.Conditional do
  @moduledoc false
  # How the serving plugs weigh the conditional and range headers of a
  # request against the validators and the size of the file they are about to
  # send.

  # plug is optional, and the plugs, the callers of this module, are defined
  # only where it is present
  @compile {:no_warn_undefined, Plug.Conn}

  @type part :: :whole | :unsatisfiable | {:range, non_neg_integer(), non_neg_integer()}

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @doc """
  Whether the client has the file already, which is answered with `304`: an
  `If-None-Match` that is `*` or matches `etag` by the weak comparison, or,
  without that header, an `If-Modified-Since` that is not before
  `last_modified`, in Unix seconds. `nil` for either when the plug sends no
  such validator. Weighed before `part/4`, as RFC 9110 orders them.
  """
  @spec not_modified?(Plug.Conn.t(), String.t() | nil, integer() | nil) :: boolean()
  def not_modified?(conn, etag, last_modified) do
    case Plug.Conn.get_req_header(conn, "if-none-match") do
      [] ->
        not_modified_since?(conn, last_modified)

      values ->
        tags = values |> Enum.flat_map(&String.split(&1, ",")) |> Enum.map(&String.trim/1)
        "*" in tags or (etag != nil and Enum.any?(tags, &(weak(&1) == etag)))
    end
  end

  defp weak("W/" <> tag), do: tag
  defp weak(tag), do: tag

  defp not_modified_since?(_conn, nil), do: false

  defp not_modified_since?(conn, last_modified) do
    with [value] <- Plug.Conn.get_req_header(conn, "if-modified-since"),
         {:ok, since} <- parse_date(value) do
      last_modified <= since
    else
      _ -> false
    end
  end

  @doc "Unix seconds as an HTTP date, such as `Sun, 06 Nov 1994 08:49:37 GMT`."
  @spec date(integer()) :: String.t()
  def date(seconds) do
    seconds |> DateTime.from_unix!() |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")
  end

  # The form `date/1` writes, which a client sends back. A date in one of the
  # two obsolete forms, or that is none, is not weighed: the file is sent.
  defp parse_date(value) do
    with [_, day, month, year, time] <-
           Regex.run(
             ~r/\A[A-Z][a-z]{2}, (\d{2}) ([A-Z][a-z]{2}) (\d{4}) (\d{2}:\d{2}:\d{2}) GMT\z/,
             String.trim(value)
           ),
         index when is_integer(index) <- Enum.find_index(@months, &(&1 == month)),
         month = String.pad_leading(Integer.to_string(index + 1), 2, "0"),
         {:ok, datetime, 0} <- DateTime.from_iso8601("#{year}-#{month}-#{day}T#{time}Z") do
      {:ok, DateTime.to_unix(datetime)}
    else
      _ -> :error
    end
  end

  @doc """
  What of a file of `size` bytes the response is: all of it, one range, or a
  range that cannot be satisfied. Only a `GET` is given a range. Several
  ranges, a range of another unit or of another form, an `If-Range` that is
  not `etag`, a file that cannot be read in ranges (`ranges?`) and an empty
  file get all of it.
  """
  @spec part(Plug.Conn.t(), non_neg_integer() | nil, String.t() | nil, boolean()) :: part()
  def part(conn, size, etag, ranges?) do
    with true <- conn.method == "GET" and ranges? and size > 0,
         [value] <- Plug.Conn.get_req_header(conn, "range"),
         true <- if_range?(conn, etag),
         [unit, spec] <- String.split(value, "=", parts: 2),
         "bytes" <- unit |> String.trim() |> String.downcase() do
      range(String.trim(spec), size)
    else
      _ -> :whole
    end
  end

  # A date never matches: with a resolution of a second it does not tell two
  # files written within one apart
  defp if_range?(conn, etag) do
    case Plug.Conn.get_req_header(conn, "if-range") do
      [] -> true
      [value] -> etag != nil and String.trim(value) == etag
      _ -> false
    end
  end

  defp range(spec, size) do
    case Regex.run(~r/\A(\d*)-(\d*)\z/, spec) do
      [_, "", ""] ->
        :whole

      [_, "", suffix] ->
        case String.to_integer(suffix) do
          length when length > 0 -> {:range, max(size - length, 0), size - 1}
          _ -> :unsatisfiable
        end

      [_, first, last] ->
        first = String.to_integer(first)
        last = if last == "", do: nil, else: String.to_integer(last)

        cond do
          last != nil and last < first -> :whole
          first >= size -> :unsatisfiable
          true -> {:range, first, min(last || size - 1, size - 1)}
        end

      nil ->
        :whole
    end
  end
end
