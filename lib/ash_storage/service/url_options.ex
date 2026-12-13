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

  The URL calculations pass `disposition: nil` with the blob's filename and
  content type. `AshStorage.Plug.Redirect` passes its decision.
  """

  defstruct [:disposition, :filename, :content_type]

  @type t :: %__MODULE__{
          disposition: :inline | :attachment | nil,
          filename: String.t() | nil,
          content_type: String.t() | nil
        }
end
