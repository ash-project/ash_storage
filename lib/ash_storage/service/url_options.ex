defmodule AshStorage.Service.UrlOptions do
  @moduledoc """
  What the response to a URL from `c:AshStorage.Service.url/3` should carry.

  | `disposition` | A service that grants `:url_disposition` makes the response |
  |---|---|
  | `:attachment` | `Content-Disposition: attachment`, with the filename when given |
  | `:inline` | `Content-Disposition: inline`, with the filename when given, and `Content-Type` as given |
  | `nil` | whatever it does by default; `filename` and `content_type` are hints |

  A value here wins over an option of the same name in the service's
  options; `nil` leaves that option in place. A service that does not grant
  `:url_disposition` ignores the disposition, and may use the filename and
  content type as hints.

  `expires_in` is an upper limit on the URL's life, in seconds. `nil`
  leaves the service's lifetime. A service whose URLs expire either
  honours the limit, giving the shorter of it and the lifetime it would
  give otherwise, or returns an error and no URL; it never returns a URL
  that outlives the limit. A service whose URLs never expire, such as an
  object's plain URL, ignores it.

  The URL calculations pass `disposition: nil` with the blob's filename and
  content type. `AshStorage.Plug.Redirect` passes its decision, and
  `AshStorage.Plug.Blobs` passes its decision and an `expires_in` when it
  redirects.
  """

  defstruct [:disposition, :filename, :content_type, :expires_in]

  @type t :: %__MODULE__{
          disposition: :inline | :attachment | nil,
          filename: String.t() | nil,
          content_type: String.t() | nil,
          expires_in: pos_integer() | nil
        }

  @doc """
  The lifetime in seconds of a URL that would live `seconds`: the shorter
  of `seconds` and the options' `expires_in`.

      iex> AshStorage.Service.UrlOptions.lifetime(%AshStorage.Service.UrlOptions{}, 3600)
      3600

      iex> options = %AshStorage.Service.UrlOptions{expires_in: 90}
      iex> AshStorage.Service.UrlOptions.lifetime(options, 3600)
      90

      iex> options = %AshStorage.Service.UrlOptions{expires_in: 7200}
      iex> AshStorage.Service.UrlOptions.lifetime(options, 3600)
      3600
  """
  @spec lifetime(t(), pos_integer()) :: pos_integer()
  def lifetime(%__MODULE__{expires_in: nil}, seconds), do: seconds
  def lifetime(%__MODULE__{expires_in: limit}, seconds), do: min(limit, seconds)
end
