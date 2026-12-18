defmodule AshStorage.Error do
  @moduledoc """
  The errors a storage service returns.

  Every callback of `AshStorage.Service` that can fail returns
  `{:error, error}` where `error` is one of these exceptions:

  | Exception | Meaning | Ash error class |
  |---|---|---|
  | `AshStorage.Error.NotFound` | no file under the key | `:invalid` |
  | `AshStorage.Error.Denied` | the service refused the credentials or the signature | `:forbidden` |
  | `AshStorage.Error.Unavailable` | the service could not be reached, or failed; worth retrying | `:unknown` |
  | `AshStorage.Error.Invalid` | the request cannot succeed as made: a key or option the service rejects, missing credentials | `:invalid` |
  | `AshStorage.Error.ChecksumMismatch` | the bytes are not the ones announced | `:invalid` |
  | `AshStorage.Error.Unsupported` | the service cannot do what was asked | `:framework` |
  | `AshStorage.Error.UnknownService` | a service name the blob resource does not declare, or does not define | `:framework` |

  The library uses the same exceptions for the same conditions when it checks
  something itself: a file that is missing when a direct upload is confirmed
  is `NotFound`, bytes that do not match the blob's checksum after a download
  are `ChecksumMismatch`. `UnknownService` is the library's alone: it comes
  from `AshStorage.Services` when a name cannot be resolved, before any
  service is called, and when an attachment names no service. So is
  `AshStorage.Error.NotDeclared` (class `:invalid`), for the name of an
  attachment, a variant or an analyzer that the resource does not declare,
  `AshStorage.Error.VariantUnavailable` (class `:invalid`), for a variant
  that cannot be had, and `AshStorage.Error.PurgeRefused` (class
  `:invalid`), for a blob that the `:purge_blob` action did not purge.

  Each is a `Splode.Error` with the class in the table, so one that leaves an
  Ash action is reported inside the Ash error of that class
  (`Ash.Error.Invalid`, `Ash.Error.Forbidden`, `Ash.Error.Framework` or
  `Ash.Error.Unknown`).

  ## Fields

  Every exception but `UnknownService`, `NotDeclared`,
  `VariantUnavailable` and `PurgeRefused` has these fields:

  - `:service` - the name of the service, or `nil` when the call has none
  - `:operation` - the callback that failed, such as `:upload` or
    `:download`
  - `:key` - the key the call was for, or `nil`

  and, depending on the exception, `:reason`, `:algorithm`, `:expected`,
  `:actual` and `:capability`; see each module. `:reason` is a status, an
  error code of the provider, or a POSIX error such as `:eacces`.

  No exception holds a service's options, request headers or a response
  body, and no message prints them, so an error can be logged as it is.

  Matching on the module is enough to tell the conditions apart:

      case AshStorage.Operations.download(blob) do
        {:ok, data} -> {:ok, data}
        {:error, %AshStorage.Error.NotFound{}} -> {:error, :gone}
        {:error, error} -> {:error, error}
      end
  """

  alias AshStorage.Error

  @type t ::
          Error.NotFound.t()
          | Error.Denied.t()
          | Error.Unavailable.t()
          | Error.Invalid.t()
          | Error.ChecksumMismatch.t()
          | Error.Unsupported.t()
          | Error.UnknownService.t()
          | Error.NotDeclared.t()
          | Error.VariantUnavailable.t()
          | Error.PurgeRefused.t()

  @doc false
  # The part of a message that says where the error came from: the
  # operation, the service and the key, whichever are known.
  @spec origin(map()) :: String.t()
  def origin(error) do
    [
      error |> Map.get(:operation) |> origin_part("in "),
      error |> Map.get(:service) |> origin_part("of service "),
      error |> Map.get(:key) |> origin_part("for key ")
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> ""
      parts -> " (" <> Enum.join(parts, ", ") <> ")"
    end
  end

  defp origin_part(nil, _label), do: nil
  defp origin_part(value, label) when is_binary(value), do: label <> inspect(value)
  defp origin_part(value, label) when is_atom(value), do: label <> inspect(value)
  defp origin_part(_value, _label), do: nil

  @doc false
  # A reason as a message shows it: a status, a code or an atom. Anything
  # else is left out, so that no term of unknown content reaches a message.
  @spec reason_text(term()) :: String.t()
  def reason_text(nil), do: ""
  def reason_text(reason) when is_integer(reason), do: ": status #{reason}"
  def reason_text(reason) when is_atom(reason), do: ": #{inspect(reason)}"
  def reason_text(reason) when is_binary(reason), do: ": #{inspect(reason)}"

  def reason_text({reason, detail}) when is_atom(reason) and is_atom(detail),
    do: ": #{inspect(reason)} #{inspect(detail)}"

  def reason_text({reason, detail}) when is_atom(reason) and is_binary(detail),
    do: ": #{inspect(reason)} #{inspect(detail)}"

  # The details stay in the exception's `:reason`, out of the message
  def reason_text({reason, detail}) when is_atom(reason) and is_list(detail),
    do: ": #{inspect(reason)}"

  def reason_text(_reason), do: ""
end
