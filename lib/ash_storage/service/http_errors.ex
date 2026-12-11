defmodule AshStorage.Service.HttpErrors do
  @moduledoc false
  # How the HTTP services (S3, AzureBlob) turn a response or a transport
  # failure into an `AshStorage.Error`. Only the status and the provider's
  # error code are kept; headers and bodies are not.

  alias AshStorage.Error

  @doc """
  The error of the service named `service` for a response with `status` and
  the provider's error `code` (or `nil`). `checksum_codes` are the codes with which the provider refuses
  a body that does not match its checksum; `checksum` holds the fields of
  the `ChecksumMismatch` for that case.
  """
  @spec from_status(
          atom() | nil,
          atom(),
          String.t() | nil,
          integer(),
          String.t() | nil,
          [String.t()],
          keyword()
        ) ::
          Error.t()
  def from_status(service, operation, key, status, code, checksum_codes \\ [], checksum \\ [])

  def from_status(service, operation, key, 404, _code, _checksum_codes, _checksum),
    do: %Error.NotFound{service: service, operation: operation, key: key}

  def from_status(service, operation, key, status, code, _checksum_codes, _checksum)
      when status in [401, 403],
      do: %Error.Denied{service: service, operation: operation, key: key, reason: code || status}

  def from_status(service, operation, key, status, code, _checksum_codes, _checksum)
      when status in [408, 429] or status in 500..599,
      do: %Error.Unavailable{
        service: service,
        operation: operation,
        key: key,
        reason: code || status
      }

  def from_status(service, operation, key, 400, code, checksum_codes, checksum)
      when is_binary(code) do
    if code in checksum_codes do
      struct(
        Error.ChecksumMismatch,
        [service: service, operation: operation, key: key] ++ checksum
      )
    else
      %Error.Invalid{service: service, operation: operation, key: key, reason: code}
    end
  end

  def from_status(service, operation, key, status, code, _checksum_codes, _checksum),
    do: %Error.Invalid{service: service, operation: operation, key: key, reason: code || status}

  @doc "The error for a request that got no response."
  @spec from_transport(atom() | nil, atom(), String.t() | nil, term()) :: Error.Unavailable.t()
  def from_transport(service, operation, key, %{reason: reason}) when is_atom(reason),
    do: %Error.Unavailable{service: service, operation: operation, key: key, reason: reason}

  def from_transport(service, operation, key, _exception),
    do: %Error.Unavailable{
      service: service,
      operation: operation,
      key: key,
      reason: :transport_error
    }

  @doc """
  The error code in an XML error body (`<Code>…</Code>`), as S3 and Azure
  answer, or `nil`.
  """
  @spec xml_code(term()) :: String.t() | nil
  def xml_code(body) when is_binary(body) do
    case Regex.run(~r"<Code>([A-Za-z0-9.]{1,128})</Code>", body) do
      [_, code] -> code
      _ -> nil
    end
  end

  def xml_code(_body), do: nil
end
