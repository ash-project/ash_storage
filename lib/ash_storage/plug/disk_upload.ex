if Code.ensure_loaded?(Plug.Conn) do
  defmodule AshStorage.Plug.DiskUpload do
    @moduledoc """
    A Plug that receives direct uploads for `AshStorage.Service.Disk`.

    A Disk service with `:upload_url` and `:upload_secret` grants `:direct_upload`,
    and its targets are `PUT` requests to this plug, mounted at the
    `:upload_url`. The plug writes the body where and as the service writes
    a file it is given. See
    [Direct uploads](direct-uploads.md#disk).

    ## Usage

    In your router:

        forward "/storage/uploads", AshStorage.Plug.DiskUpload,
          blob_resource: MyApp.Storage.Blob,
          service: :local

    ## Options

    - `:service` - (required) the Disk service: a `{AshStorage.Service.Disk,
      opts}` tuple, or the name of a service that `:blob_resource` declares,
      resolved on each request, so a definition from runtime configuration is
      seen. The service must be `AshStorage.Service.Disk` with `:upload_url`
      and `:upload_secret`, and its definition must not have `:tenant_opts`: a
      request has a key and no tenant. A mount that breaks one of these raises
      `ArgumentError`, in `init/1` where its options show it, else on each
      request.
    - `:blob_resource` - the blob resource that declares the service `:service`
      names.
    - `:max_lifetime_seconds` - the longest lifetime a target may have been
      issued with, a positive integer. A target issued for longer gets `403`,
      however much time it has left.

    The token of a target is signed with the service's `:upload_secret`.

    ## Requests

    A request is checked in this order, and the first check that fails gives
    the answer:

    | Check | Answer when it fails |
    |---|---|
    | the method is `PUT` | `405` |
    | the path below the mount is a valid key | `404` |
    | the `token` parameter is the key's, and has not expired | `403` |
    | `Content-Type` is `application/octet-stream` | `415` |
    | `Content-Length`, when sent, is the declared size | `413` when larger, `400` otherwise |
    | no file is stored under the key, and the key is not a directory | `409` |
    | the body, read in pieces of at most 1 MB, is the declared size | `413` as soon as more arrives, `400` when it ends short |
    | the SHA-256 of the body is the declared one, when one was declared | `422` |

    Then `201` with an empty body. A key that the service would not keep
    inside its root gets `404` before the body is read. An error of the file
    system, such as a key below a file or a name too long for the file
    beside the key, gets `500`. A client that closes the connection in the
    body gets no answer, and nothing is stored.

    The body is written to a file beside the key, `<key>.upload-<random>`,
    and linked to the key at the end, so a file stored under the key in the
    meantime is not replaced and the request gets `409`. The file beside the
    key is removed after the request, whether it failed or not, unless the
    process handling it is killed, as when the server shuts down with an
    upload in flight: then it stays, and nothing removes it.

    A target takes an upload while it is valid and nothing is stored under
    its key. Once a file is stored, the target gets `409`; after the file is
    deleted, the target takes another upload until it expires. When an
    attach refuses an upload, it deletes the file and keeps the blob
    pending, so the client can send the right file to the same target. A
    file sent to the target of a blob that was purged after it was attached
    belongs to no blob, and no sweep finds it; `:upload_expires_in` of
    `AshStorage.Operations.prepare_direct_upload/3` bounds how long that is
    possible.

    The body must reach the plug unread. Behind `Plug.Parsers`, a body sent
    as JSON or as a form is read by the parser first; the plug answers such a
    request `415`, as it is not `application/octet-stream`. A parser that
    passes `application/octet-stream` on, as `pass: ["*/*"]` does, leaves the
    body to the plug.

    Every response carries `X-Content-Type-Options: nosniff`.
    """

    @behaviour Plug

    alias AshStorage.Plug.KeyService
    alias AshStorage.Service.Disk

    @read_length 1_000_000
    @options [:service, :blob_resource, :max_lifetime_seconds]

    @impl true
    def init(opts) do
      case Keyword.keys(opts) -- @options do
        [] ->
          :ok

        unknown ->
          raise ArgumentError,
                "#{inspect(__MODULE__)}: unknown options #{inspect(unknown)}. " <>
                  "Expected: #{inspect(@options)}"
      end

      mount = KeyService.init(__MODULE__, opts)

      with %{service: {module, _opts}} when module != Disk <- mount do
        raise ArgumentError,
              "#{inspect(__MODULE__)}: receives uploads for AshStorage.Service.Disk only, " <>
                "got #{inspect(module)}"
      end

      %{mount: mount, max_lifetime_seconds: max_lifetime!(opts[:max_lifetime_seconds])}
    end

    defp max_lifetime!(nil), do: nil
    defp max_lifetime!(seconds) when is_integer(seconds) and seconds > 0, do: seconds

    defp max_lifetime!(other) do
      raise ArgumentError,
            "#{inspect(__MODULE__)}: invalid :max_lifetime_seconds option #{inspect(other)}. " <>
              "Expected a positive integer"
    end

    @impl true
    def call(conn, opts) do
      conn = Plug.Conn.put_resp_header(conn, "x-content-type-options", "nosniff")

      if conn.method == "PUT" do
        receive_upload(conn, opts)
      else
        conn
        |> Plug.Conn.put_resp_header("allow", "PUT")
        |> respond(405)
      end
    end

    defp receive_upload(conn, opts) do
      {module, ctx} = KeyService.resolve!(__MODULE__, opts.mount, [:direct_upload])

      unless module == Disk do
        raise ArgumentError,
              "#{inspect(__MODULE__)}: receives uploads for AshStorage.Service.Disk only, " <>
                "got #{inspect(module)}"
      end

      with {:ok, key} <- key(conn),
           {:ok, upload} <- verify_token(conn, key, ctx, opts),
           :ok <- content_type(conn),
           :ok <- content_length(conn, upload.byte_size),
           :ok <- vacant(key, ctx) do
        write(conn, key, ctx, upload)
      else
        {:error, status} -> respond(conn, status)
      end
    end

    # The path below the mount, each segment percent-decoded, as
    # `AshStorage.Service.Disk.direct_upload/3` encodes it, checked as the
    # serving plugs check a key: the token must name it too, and the service
    # keeps the file inside its root
    defp key(conn) do
      key = Enum.map_join(conn.path_info, "/", &URI.decode/1)

      case AshStorage.Key.validate_lookup(key) do
        :ok -> {:ok, key}
        {:error, _reason} -> {:error, 404}
      end
    end

    defp verify_token(conn, key, ctx, opts) do
      conn = Plug.Conn.fetch_query_params(conn)
      secret = Keyword.fetch!(ctx.service_opts, :upload_secret)

      verify_opts = [purpose: :upload, max_lifetime_seconds: opts.max_lifetime_seconds]

      with token when is_binary(token) <- conn.query_params["token"],
           {:ok, %{"s" => ^key, "z" => size} = claims} when is_integer(size) <-
             AshStorage.Token.verify(token, secret, verify_opts) do
        {:ok, %{byte_size: size, sha256: claims["c"]}}
      else
        _ -> {:error, 403}
      end
    end

    defp content_type(conn) do
      with [value] <- Plug.Conn.get_req_header(conn, "content-type"),
           {:ok, "application", "octet-stream", _params} <- Plug.Conn.Utils.content_type(value) do
        :ok
      else
        _ -> {:error, 415}
      end
    end

    defp content_length(conn, size) do
      case Plug.Conn.get_req_header(conn, "content-length") do
        [] ->
          :ok

        [value] ->
          case Integer.parse(value) do
            {^size, ""} -> :ok
            {length, ""} when length > size -> {:error, 413}
            _ -> {:error, 400}
          end

        _ ->
          {:error, 400}
      end
    end

    # One upload per target: a key that holds a file is not written to, and
    # the write does not replace a file stored while the body was read. A key
    # the service would not keep inside its root gets `404`, as the serving
    # plugs answer it.
    defp vacant(key, ctx) do
      case Disk.file_path(key, ctx) do
        {:error, %AshStorage.Error.NotFound{}} -> :ok
        {:ok, _path, _stat} -> {:error, 409}
        {:error, %AshStorage.Error.Invalid{}} -> {:error, 404}
        {:error, _error} -> {:error, 500}
      end
    end

    defp write(conn, key, ctx, upload) do
      read_body = fn file, write -> read_body(conn, file, write, upload.byte_size, 0) end

      accept = fn
        size, _sha256 when size != upload.byte_size -> {:error, 400}
        _size, sha256 when upload.sha256 not in [nil, sha256] -> {:error, 422}
        _size, _sha256 -> :ok
      end

      # `nil` when the file could not be opened, before the body was read
      case Disk.write(key, ctx, read_body, accept, replace: false) do
        {:ok, _written, read} -> respond(read, 201)
        {:error, status, read} when is_integer(status) -> respond(read || conn, status)
        {:error, :eexist, read} -> respond(read || conn, 409)
        {:error, _reason, read} -> respond(read || conn, 500)
      end
    end

    defp read_body(conn, file, write, size, read) do
      case Plug.Conn.read_body(conn, length: @read_length, read_length: @read_length) do
        {status, chunk, conn} when status in [:ok, :more] ->
          read = read + byte_size(chunk)

          cond do
            read > size ->
              {:error, 413, conn}

            status == :ok ->
              write_chunk(file, write, chunk, conn, fn file -> {:ok, file, conn} end)

            true ->
              write_chunk(file, write, chunk, conn, &read_body(conn, &1, write, size, read))
          end

        {:error, _reason} ->
          {:error, 400, conn}
      end
    end

    defp write_chunk(file, write, chunk, conn, next) do
      case write.(file, chunk) do
        {:ok, file} -> next.(file)
        {:error, reason} -> {:error, reason, conn}
      end
    end

    defp respond(conn, status) do
      conn |> Plug.Conn.send_resp(status, "") |> Plug.Conn.halt()
    end
  end
end
