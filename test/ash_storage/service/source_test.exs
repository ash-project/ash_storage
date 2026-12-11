defmodule AshStorage.Service.SourceTest do
  use ExUnit.Case, async: true

  alias AshStorage.Service.Source

  test "new/2 computes the size and the SHA-256, and keeps the options" do
    source = Source.new(["ab", "c"], filename: "a.txt", content_type: "text/plain", path: "/a")

    assert source.byte_size == 3
    assert source.checksum == {:sha256, Base.encode64(:crypto.hash(:sha256, "abc"))}
    assert {source.filename, source.content_type, source.path} == {"a.txt", "text/plain", "/a"}
  end

  test "stream/1 yields binaries of at most 64 KiB, and nothing for an empty source" do
    data = :binary.copy("x", 65_536 * 2 + 10)
    chunks = data |> Source.new() |> Source.stream() |> Enum.to_list()

    assert Enum.map(chunks, &byte_size/1) == [65_536, 65_536, 10]
    assert Enum.join(chunks) == data
    assert "" |> Source.new() |> Source.stream() |> Enum.to_list() == []
  end

  test "binary/1 gives the bytes" do
    assert "abc" == ["a", ["b", "c"]] |> Source.new() |> Source.binary()
  end

  test "checksum/2 gives the SHA-256 it carries, and an MD5 on request" do
    source = Source.new("abc")

    assert Source.checksum(source, :sha256) == source.checksum
    assert Source.checksum(source, :md5) == {:md5, Base.encode64(:erlang.md5("abc"))}
  end

  test "a body that is a stream is read through stream/1 and binary/1" do
    source = %{Source.new("") | body: Stream.map(["ab", "c"], & &1), byte_size: 3}

    assert Enum.to_list(Source.stream(source)) == ["ab", "c"]
    assert Source.binary(source) == "abc"
  end
end
