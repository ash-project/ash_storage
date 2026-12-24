defmodule AshStorage.Key do
  @moduledoc """
  A storage key uniquely names a file managed by a storage service.

  This module implements the rules a storage key must follow, and provides APIs for validating them.

  The `validate/1` API is what determines whether a key may be stored. It runs after the key for
  an attachment or variant has been resolved, before anything is uploaded and before a blob record
  is created.

  A key is made of segments separated by `/`, and a segment may contain only ASCII letters, digits,
  `.`, `_` and `-`, and must not end with `.`.

  A valid key also:

  - is between 1 and 1024 bytes long;
  - is relative: it does not start or end with `/`;
  - has no empty segment (`a//b`), no `.` segment and no `..` segment.

  A key is never rewritten: one that breaks a rule is rejected. The library adds one thing to a
  key it chooses or an attachment's `path` returns: an extension for the file's content type,
  as `extension/1` gives it, when the key has none.

  A key also names one file per service: one that another blob already uses
  is refused with the reason `:taken`, which `validate/1` does not check. See
  [Choosing keys with `path`](storage-keys.md#choosing-keys-with-path).

  Use `validate/1` in a test to check what an attachment's `path` function returns. See
  [Storage keys](storage-keys.md).
  """

  @max_bytes 1024

  @typedoc "Why a key was rejected."
  @type reason ::
          :not_a_binary
          | :empty
          | :too_long
          | :invalid_character
          | :absolute
          | :trailing_slash
          | :parent_segment
          | :empty_segment
          | :dot_segment
          | :trailing_dot
          | :taken

  @typedoc """
  The error: `AshStorage.Error.Invalid` with the reason and, when the
  rejected key is a string, the key. When the tenant that would prefix a
  key is rejected, the reason is `{:tenant, reason}` and the error holds no
  key.
  """
  @type error :: AshStorage.Error.Invalid.t()

  @doc """
  Checks a key that is about to be stored.

      iex> AshStorage.Key.validate("org-1/covers/3f9a")
      :ok

      iex> AshStorage.Key.validate("../etc/passwd")
      {:error, %AshStorage.Error.Invalid{reason: :parent_segment, key: "../etc/passwd"}}

      iex> AshStorage.Key.validate("/covers/3f9a")
      {:error, %AshStorage.Error.Invalid{reason: :absolute, key: "/covers/3f9a"}}

      iex> AshStorage.Key.validate("covers/my photo.png")
      {:error, %AshStorage.Error.Invalid{reason: :invalid_character, key: "covers/my photo.png"}}
  """
  @spec validate(term()) :: :ok | {:error, error()}
  def validate(key), do: result(check(key), key)

  @generic_types ["application/octet-stream", "binary/octet-stream"]

  @doc """
  The extension, with its dot, that a key for a file of `content_type` ends
  in, or `""` when there is none.

  It is the first extension registered for the type with the `MIME` library,
  of those that `MIME` reads back as the same type, so that a file served by
  its key is sent with the type it was stored with. Parameters and case are
  ignored. There is none for `nil`, for `application/octet-stream` and
  `binary/octet-stream`, and for a type `MIME` does not know. Types an
  application adds with `config :mime, :types` count.

      iex> AshStorage.Key.extension("image/jpeg")
      ".jpg"

      iex> AshStorage.Key.extension("Text/Plain; charset=utf-8")
      ".txt"

      iex> AshStorage.Key.extension("application/octet-stream")
      ""

      iex> AshStorage.Key.extension(nil)
      ""
  """
  @spec extension(String.t() | nil) :: String.t()
  def extension(nil), do: ""

  def extension(content_type) when is_binary(content_type) do
    type =
      content_type |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()

    with false <- type in @generic_types,
         extension when is_binary(extension) <-
           type |> MIME.extensions() |> Enum.find(&reads_back?(&1, type)) do
      "." <> extension
    else
      _ -> ""
    end
  end

  # The type a path ending in the extension has, which is how a key is read;
  # an extension an application registered may not fit into a key
  defp reads_back?(extension, type) do
    path = "key." <> extension
    MIME.from_path(path) == type and check(path) == :ok
  end

  @doc false
  # `key` ending in the extension for `content_type`, unless its last
  # segment has an extension already
  @spec put_extension(String.t(), String.t() | nil) :: String.t()
  def put_extension(key, content_type) do
    if Path.extname(key) == "", do: key <> extension(content_type), else: key
  end

  # The check the serving plugs apply to a key taken from a request. It only
  # refuses what could reach outside the store: an empty key, an ASCII control
  # character, an absolute path, and a `..` segment, with `\` counted as a
  # separator as well. Everything else, including characters outside the set
  # that `validate/1` allows, is left to the service, so that files stored
  # before `validate/1` existed can still be served.
  @doc false
  @spec validate_lookup(term()) :: :ok | {:error, error()}
  def validate_lookup(key), do: result(check_lookup(key), key)

  # A tenant becomes the first segment of a key, so it has to be one valid segment.
  @doc false
  @spec validate_tenant(term()) :: :ok | {:error, error()}
  def validate_tenant(tenant) do
    reason =
      if is_binary(tenant) and String.contains?(tenant, "/"),
        do: :separator,
        else: check(tenant)

    case reason do
      :ok -> :ok
      reason -> {:error, %AshStorage.Error.Invalid{reason: {:tenant, reason}}}
    end
  end

  defp result(:ok, _key), do: :ok

  defp result(reason, key) do
    {:error, %AshStorage.Error.Invalid{key: if(is_binary(key), do: key), reason: reason}}
  end

  defp check(key) when not is_binary(key), do: :not_a_binary
  defp check(""), do: :empty
  defp check(key) when byte_size(key) > @max_bytes, do: :too_long

  defp check(key) do
    cond do
      # Works on bytes: every byte of a non-ASCII character is outside the set.
      not String.match?(key, ~r/\A[A-Za-z0-9._\/-]+\z/) -> :invalid_character
      String.starts_with?(key, "/") -> :absolute
      String.ends_with?(key, "/") -> :trailing_slash
      true -> check_segments(String.split(key, "/"))
    end
  end

  defp check_segments(segments) do
    cond do
      ".." in segments -> :parent_segment
      "" in segments -> :empty_segment
      "." in segments -> :dot_segment
      Enum.any?(segments, &String.ends_with?(&1, ".")) -> :trailing_dot
      true -> :ok
    end
  end

  defp check_lookup(key) when not is_binary(key), do: :not_a_binary
  defp check_lookup(""), do: :empty

  defp check_lookup(key) do
    cond do
      String.match?(key, ~r/[\x00-\x1F\x7F]/) -> :invalid_character
      String.starts_with?(key, ["/", "\\"]) -> :absolute
      ".." in String.split(key, ["/", "\\"]) -> :parent_segment
      true -> :ok
    end
  end
end
