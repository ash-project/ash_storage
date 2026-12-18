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
  content type. `AshStorage.Plug.Blobs` passes its decision and an
  `expires_in` when it redirects.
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

  @doc """
  The `Content-Disposition` header value for the options' `disposition`
  and `filename`, as `AshStorage.Plug.Blobs` sends it, or `nil` when
  `disposition` is `nil`. For a service that grants `:url_disposition` and
  has its storage provider set the header from the URL.

  The filename loses control characters, quotes, backslashes and slashes,
  and is cut to 255 characters; one that is left empty is not sent. A
  name with characters outside printable ASCII, or with `%`, is sent in
  both forms: `filename` with each such character replaced by `_`, and
  `filename*` with the name in UTF-8, percent-encoded.

      iex> options = %AshStorage.Service.UrlOptions{disposition: :inline, filename: "report.pdf"}
      iex> AshStorage.Service.UrlOptions.content_disposition(options)
      ~s(inline; filename="report.pdf")

      iex> options = %AshStorage.Service.UrlOptions{disposition: :attachment}
      iex> AshStorage.Service.UrlOptions.content_disposition(options)
      "attachment"

      iex> AshStorage.Service.UrlOptions.content_disposition(%AshStorage.Service.UrlOptions{})
      nil
  """
  @spec content_disposition(t()) :: String.t() | nil
  def content_disposition(%__MODULE__{disposition: nil}), do: nil

  def content_disposition(%__MODULE__{disposition: disposition, filename: filename})
      when disposition in [:inline, :attachment],
      do: AshStorage.Plug.ResponseMetadata.content_disposition(disposition, filename)
end
