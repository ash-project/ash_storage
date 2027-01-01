defmodule AshStorage.Pipeline.SignedId do
  @moduledoc false
  # Signed blob ids: `AshStorage.Token`s of the purpose `attach_blob`, which
  # name a blob for one attachment of one host resource, in one tenant, and
  # with `bind_actor?` for one actor. The blob resource's `signing_secret`
  # signs them. An id never lives longer than the blob resource's grace
  # period, counted from the blob's `updated_at`, so that the sweep cannot
  # purge a blob whose id is still valid.

  require Logger

  alias AshStorage.BlobResource.Info, as: BlobInfo
  alias AshStorage.Pipeline.{BlobKey, Purge, Rows, Scope, Target}
  alias AshStorage.Token

  @default_expires_in 86_400

  @typedoc "What `check/3` found, for `sign/4`."
  @type plan :: %{
          expires_in: pos_integer(),
          issued_at: integer(),
          actor: String.t() | nil
        }

  @type issue_error ::
          AshStorage.Error.Invalid.t() | Exception.t()

  @doc """
  Signs an id for `blob` under the target's attachment.

  Options: `:expires_in`, seconds (default: a day, or the grace period when
  that is shorter), and `:bind_actor?`. Raises when the blob resource has no
  `signing_secret`, when `blob` is not one of the target's blob resource, or
  when `:expires_in` is not a positive integer.
  """
  @spec issue(struct(), Target.t(), Scope.t(), keyword()) ::
          {:ok, String.t(), DateTime.t()} | {:error, issue_error() | term()}
  def issue(%blob_resource{} = blob, %Target{} = target, %Scope{} = scope, opts) do
    if blob_resource != target.blob_resource do
      raise ArgumentError,
            "expected a blob of #{inspect(target.blob_resource)}, the blob resource of " <>
              "#{inspect(target.resource)}, got one of #{inspect(blob_resource)}"
    end

    with {:ok, plan} <- check(target, scope, opts),
         :ok <- attachable(blob) do
      sign(blob, target, scope, plan)
    end
  end

  @doc """
  Everything that can refuse an id before there is a blob: the secret, the
  lifetime and the actor. The issue time is taken here, so that a blob
  created after this call is always young enough for the id.
  """
  @spec check(Target.t(), Scope.t(), keyword()) ::
          {:ok, plan()} | {:error, Exception.t()}
  def check(%Target{} = target, %Scope{} = scope, opts) do
    # raises without one; `sign/4` reads it again when it signs
    secret!(target.blob_resource)
    grace = grace_seconds(target.blob_resource)

    with {:ok, expires_in} <- expires_in(Keyword.get(opts, :expires_in), grace),
         {:ok, actor} <- bound_actor(Keyword.get(opts, :bind_actor?, false), scope.actor) do
      {:ok,
       %{
         expires_in: expires_in,
         issued_at: System.system_time(:second),
         actor: actor
       }}
    end
  end

  @doc """
  Signs the id `check/3` planned. A blob whose `updated_at` plus the grace
  period ends before the id would is stamped first when no attachment row
  references it, so that the sweep keeps it while the id is valid. A blob
  that a row references is stamped by the detach that lets go of it.
  """
  @spec sign(struct(), Target.t(), Scope.t(), plan()) ::
          {:ok, String.t(), DateTime.t()} | {:error, term()}
  def sign(blob, %Target{} = target, %Scope{} = scope, plan) do
    expires_at = DateTime.from_unix!(plan.issued_at + plan.expires_in)

    with :ok <- outlast_sweep(blob, target, scope, expires_at) do
      claims = %{
        "b" => to_string(BlobKey.value(blob)),
        "r" => inspect(target.resource),
        "a" => to_string(target.attachment.name),
        "n" => tenant_claim(scope, target),
        "u" => plan.actor
      }

      token =
        Token.sign(claims, secret!(target.blob_resource),
          purpose: :attach_blob,
          expires_in: plan.expires_in,
          issued_at: plan.issued_at
        )

      {:ok, token, expires_at}
    end
  end

  @doc """
  Verifies a signed id for the target's attachment, in the scope's tenant and
  for its actor, and returns the blob's key as a string. Nothing is read.
  Every refusal but an expired id is `:invalid`, and its reason is logged at
  the `:debug` level, without the id.
  """
  @spec verify(term(), Target.t(), Scope.t()) :: {:ok, String.t()} | {:error, :invalid | :expired}
  def verify(signed_id, %Target{} = target, %Scope{} = scope) do
    secret = secret!(target.blob_resource)
    grace = grace_seconds(target.blob_resource)

    case Token.verify(signed_id, secret, purpose: :attach_blob, max_lifetime_seconds: grace) do
      {:ok, claims} ->
        case check_claims(claims, target, scope) do
          :ok -> {:ok, claims["b"]}
          {:error, reason} -> refuse(target, :invalid, reason)
        end

      {:error, :expired} ->
        refuse(target, :expired, "it has expired")

      {:error, :lifetime_exceeded} ->
        refuse(target, :invalid, "its lifetime is longer than the grace period")

      {:error, :wrong_purpose} ->
        refuse(target, :invalid, "it is a token of another purpose")

      {:error, :invalid} ->
        refuse(target, :invalid, "it is not a signed blob id, or its signature does not match")
    end
  end

  @doc """
  The blob resource's `signing_secret`. Raises when it has none: that is a
  mistake in the application, not in the request.
  """
  @spec secret!(Ash.Resource.t()) :: Token.secret()
  def secret!(blob_resource) do
    case BlobInfo.signing_secret(blob_resource) do
      nil ->
        raise ArgumentError,
              "#{inspect(blob_resource)} has no signing_secret in its blob section, " <>
                "which signed blob ids need"

      secret ->
        secret
    end
  end

  defp grace_seconds(blob_resource),
    do: blob_resource |> BlobInfo.grace_period() |> BlobInfo.seconds()

  defp expires_in(nil, grace), do: {:ok, min(@default_expires_in, grace)}

  defp expires_in(seconds, grace) when is_integer(seconds) and seconds > 0 do
    if seconds <= grace,
      do: {:ok, seconds},
      else:
        {:error,
         Ash.Error.Changes.InvalidArgument.exception(
           field: :expires_in,
           message: "must be at most %{max} seconds, the blob resource's grace period",
           vars: [max: grace]
         )}
  end

  defp expires_in(other, _grace) do
    raise ArgumentError,
          "invalid :expires_in option #{inspect(other)}. Expected a positive integer"
  end

  defp bound_actor(false, _actor), do: {:ok, nil}

  defp bound_actor(true, actor) do
    case actor_digest(actor) do
      {:ok, digest} ->
        {:ok, digest}

      :error ->
        {:error,
         Ash.Error.Changes.InvalidArgument.exception(
           field: :bind_actor?,
           message:
             "needs an actor with an identity: a record whose primary key has no nil " <>
               "or empty part, a non-empty string or an integer"
         )}
    end
  end

  defp bound_actor(other, _actor) do
    raise ArgumentError, "invalid :bind_actor? option #{inspect(other)}. Expected a boolean"
  end

  defp attachable(%{variant_of_blob_id: nil, state: state}) when state != :purging, do: :ok

  defp attachable(blob) do
    {:error,
     %AshStorage.Error.Invalid{operation: :sign_blob_id, key: blob.key, reason: :not_attachable}}
  end

  defp outlast_sweep(blob, target, scope, expires_at) do
    kept_until = DateTime.add(blob.updated_at, grace_seconds(target.blob_resource), :second)

    if DateTime.compare(kept_until, expires_at) != :lt do
      :ok
    else
      case Purge.referenced?(blob, scope) do
        {:ok, true} ->
          :ok

        {:ok, false} ->
          with {:ok, _blob} <- Rows.touch_blob(blob, Scope.to_opts(scope)), do: :ok

        {:error, _} = error ->
          error
      end
    end
  end

  defp tenant_claim(%Scope{tenant: nil}, _target), do: nil

  defp tenant_claim(%Scope{tenant: tenant}, target),
    do: tenant |> Scope.to_tenant(target.blob_resource) |> to_string()

  # The actor's identity: a record of an Ash resource by its resource and its
  # primary key, a string or an integer as it is. The digest gives the claim a
  # fixed length and keeps the kinds apart, so that a record never matches a
  # string. A record with a `nil` or empty key value, such as one that is not
  # saved, has none, and neither has one whose key value cannot be a string;
  # nor has the empty string.
  defp actor_digest(%resource{} = record) do
    with true <- Ash.Resource.Info.resource?(resource),
         [_ | _] = keys <- Ash.Resource.Info.primary_key(resource),
         {:ok, values} <- key_strings(record, keys) do
      {:ok, digest(["record", inspect(resource) | values])}
    else
      _ -> :error
    end
  end

  defp actor_digest(actor) when is_binary(actor) and actor != "",
    do: {:ok, digest(["string", actor])}

  defp actor_digest(actor) when is_integer(actor),
    do: {:ok, digest(["integer", Integer.to_string(actor)])}

  defp actor_digest(_actor), do: :error

  defp key_strings(record, keys) do
    Enum.reduce_while(keys, {:ok, []}, fn key, {:ok, acc} ->
      case key_string(Map.get(record, key)) do
        {:ok, string} -> {:cont, {:ok, acc ++ [string]}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp key_string(nil), do: :error
  defp key_string(""), do: :error
  defp key_string(value) when is_binary(value), do: {:ok, value}
  defp key_string(value) when is_integer(value), do: {:ok, Integer.to_string(value)}

  defp key_string(value) when is_list(value), do: :error

  defp key_string(value) do
    with true <- String.Chars.impl_for(value) != nil,
         string when string != "" <- to_string(value),
         do: {:ok, string},
         else: (_ -> :error)
  end

  defp digest(parts) do
    :sha256
    |> :crypto.hash(Enum.map(parts, &[<<byte_size(&1)::32>>, &1]))
    |> binary_part(0, 16)
    |> Base.url_encode64(padding: false)
  end

  defp check_claims(claims, target, scope) do
    cond do
      not is_binary(claims["b"]) ->
        {:error, "it names no blob"}

      claims["r"] != inspect(target.resource) ->
        {:error, "it was signed for another resource"}

      claims["a"] != to_string(target.attachment.name) ->
        {:error, "it was signed for another attachment"}

      claims["n"] != tenant_claim(scope, target) ->
        {:error, "the tenant does not match"}

      Map.has_key?(claims, "u") and actor_digest(scope.actor) != {:ok, claims["u"]} ->
        {:error, "it is bound to another actor"}

      true ->
        :ok
    end
  end

  defp refuse(target, result, reason) do
    Logger.debug(fn ->
      "attach_blob refused a signed blob id for #{inspect(target.resource)} " <>
        "#{inspect(target.attachment.name)}: #{reason}"
    end)

    {:error, result}
  end
end
