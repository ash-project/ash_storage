defmodule AshStorage.Service.S3UrlTest do
  use ExUnit.Case, async: true

  import AshStorage.Test.Helpers, only: [url!: 3, url!: 4]

  alias AshStorage.Error.Invalid
  alias AshStorage.Service.{Context, S3, UrlOptions}

  defp context(opts) do
    Context.new(
      Keyword.merge(
        [bucket: "test-bucket", region: "us-east-1", endpoint_url: "https://s3.example.com"],
        opts
      )
    )
  end

  test "URLs use the S3 endpoint when no public base URL is set" do
    assert url!(S3, "key", context(prefix: "uploads/")) ==
             "https://s3.example.com/test-bucket/uploads/key"

    assert url!(S3, "key", context(public_base_url: "", prefix: "uploads/")) ==
             "https://s3.example.com/test-bucket/uploads/key"
  end

  test "public URLs join the base path, prefix, and key without adding the bucket" do
    for {base_url, prefix, path} <- [
          {"https://cdn.example.com", nil, "/key"},
          {"https://cdn.example.com/", "uploads/", "/uploads/key"},
          {"https://cdn.example.com/media", "uploads/", "/media/uploads/key"},
          {"https://cdn.example.com/media/", "", "/media/key"}
        ] do
      assert url!(S3, "key", context(public_base_url: base_url, prefix: prefix)) ==
               "https://cdn.example.com" <> path
    end
  end

  test "presigned URLs ignore the public base URL" do
    ctx =
      context(
        public_base_url: "https://cdn.example.com",
        prefix: "uploads/",
        presigned: true,
        access_key_id: "test-access-key",
        secret_access_key: "test-secret-key"
      )

    uri = S3 |> url!("key", ctx) |> URI.parse()

    assert uri.host == "s3.example.com"
    assert uri.path == "/test-bucket/uploads/key"
    assert URI.decode_query(uri.query)["X-Amz-Signature"]
  end

  # Keys that a URL would read otherwise, and the path each is written as
  @odd_keys [
    {"a b/#{"été"}.txt", "a%20b/%C3%A9t%C3%A9.txt"},
    {"p/a%41b", "p/a%2541b"},
    {"p/q?x=1", "p/q%3Fx%3D1"},
    {"p/h#x", "p/h%23x"}
  ]

  test "every URL carries the key percent-encoded" do
    for {key, path} <- @odd_keys do
      assert url!(S3, key, context([])) == "https://s3.example.com/test-bucket/" <> path

      assert url!(S3, key, context(public_base_url: "https://cdn.example.com")) ==
               "https://cdn.example.com/" <> path

      uri = S3 |> url!(key, presigned()) |> URI.parse()
      assert uri.path == "/test-bucket/" <> path
      assert query(URI.to_string(uri))["X-Amz-Signature"]
    end
  end

  defp presigned(opts \\ []) do
    context(
      [
        presigned: true,
        access_key_id: "test-access-key",
        secret_access_key: "test-secret-key"
      ] ++ opts
    )
  end

  defp query(url), do: url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

  # The signature S3 computes for `url`: the presigner's, run again at the
  # date and over the query the URL carries
  defp expected_signature(url) do
    uri = URI.parse(url)
    params = URI.decode_query(uri.query)
    {:ok, datetime} = NaiveDateTime.from_iso8601(basic_to_extended(params["X-Amz-Date"]))

    query =
      for {name, value} <- params, String.starts_with?(name, "response-"), do: {name, value}

    signed =
      ReqS3.presign_url(
        bucket: "test-bucket",
        key: String.trim_leading(uri.path, "/test-bucket/"),
        endpoint_url: "https://s3.example.com",
        region: "us-east-1",
        access_key_id: "test-access-key",
        secret_access_key: "test-secret-key",
        datetime: DateTime.from_naive!(datetime, "Etc/UTC"),
        expires: String.to_integer(params["X-Amz-Expires"]),
        query: query
      )

    query(signed)["X-Amz-Signature"]
  end

  defp basic_to_extended(
         <<y::binary-4, m::binary-2, d::binary-2, "T", h::binary-2, mi::binary-2, s::binary-2,
           "Z">>
       ),
       do: "#{y}-#{m}-#{d}T#{h}:#{mi}:#{s}"

  test "a presigned URL carries the disposition, filename and content type, signed" do
    url =
      url!(S3, "photo.png", presigned(),
        disposition: :attachment,
        filename: "my photo.png",
        content_type: "image/png"
      )

    params = query(url)
    assert params["response-content-disposition"] == ~s(attachment; filename="my photo.png")
    assert params["response-content-type"] == "image/png"
    assert params["X-Amz-Signature"] == expected_signature(url)

    # the parameters are part of what is signed: another value is another signature
    tampered = String.replace(url, "image%2Fpng", "text%2Fhtml")
    assert tampered != url
    refute query(tampered)["X-Amz-Signature"] == expected_signature(tampered)
  end

  test "an inline disposition without a content type adds only the disposition" do
    params = query(url!(S3, "photo.png", presigned(), disposition: :inline))

    assert params["response-content-disposition"] == "inline"
    refute Map.has_key?(params, "response-content-type")
  end

  test "a non-ASCII filename gets an ASCII fallback and its UTF-8 form" do
    params = query(url!(S3, "k", presigned(), disposition: :attachment, filename: "été.txt"))

    assert params["response-content-disposition"] ==
             ~s(attachment; filename="_t_.txt"; filename*=UTF-8''%C3%A9t%C3%A9.txt)
  end

  test "no response parameters without a disposition, or without presigning" do
    params = query(url!(S3, "k", presigned(), filename: "a.png", content_type: "image/png"))
    refute Map.has_key?(params, "response-content-disposition")
    refute Map.has_key?(params, "response-content-type")

    assert url!(S3, "k", context([]), disposition: :attachment, filename: "a.png") ==
             "https://s3.example.com/test-bucket/k"
  end

  test "grants :url_disposition only with presigned: true" do
    assert :url_disposition in S3.capabilities(presigned())
    refute :url_disposition in S3.capabilities(context([]))
    assert :url in S3.capabilities(context([]))
  end

  test "a presigned URL without credentials is Invalid, not a raise" do
    ctx =
      context(
        presigned: true,
        access_key_id_env: "ASH_STORAGE_NO_SUCH_ENV",
        secret_access_key_env: "ASH_STORAGE_NO_SUCH_ENV"
      )

    assert {:error, %Invalid{operation: :url, key: "k", reason: :missing_credentials}} =
             S3.url("k", ctx, %UrlOptions{})
  end
end
