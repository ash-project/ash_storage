defmodule AshStorage.KeyTest do
  use ExUnit.Case, async: true

  alias AshStorage.Key

  doctest AshStorage.Key

  @max String.duplicate("a", 1024)

  describe "generate_key/0" do
    test "returns a 56-character hex string" do
      key = AshStorage.generate_key()
      assert String.length(key) == 56
      assert key =~ ~r/\A[0-9a-f]{56}\z/
    end

    test "generates unique keys" do
      keys = for _ <- 1..100, do: AshStorage.generate_key()
      assert length(Enum.uniq(keys)) == 100
    end
  end

  describe "extension/1" do
    test "gives the first extension that is read back as the type" do
      for {content_type, extension} <- [
            {"image/jpeg", ".jpg"},
            {"image/png", ".png"},
            {"image/webp", ".webp"},
            {"image/svg+xml", ".svg"},
            {"application/pdf", ".pdf"},
            {"text/plain", ".txt"},
            {"video/mp4", ".mp4"},
            {"audio/mpeg", ".mp3"},
            {"text/html; charset=utf-8", ".html"},
            {" IMAGE/JPEG ", ".jpg"}
          ] do
        assert Key.extension(content_type) == extension, content_type
      end
    end

    test "gives none for a type that has none, or whose extension is another type's" do
      for content_type <- [
            nil,
            "",
            "jpeg",
            "application/octet-stream",
            "Application/Octet-Stream; x=y",
            "binary/octet-stream",
            "application/x-unknown",
            # `MIME` gives `xml` for it, which is `text/xml`
            "application/vnd.example+xml"
          ] do
        assert Key.extension(content_type) == "", inspect(content_type)
      end
    end

    test "every type MIME knows gets an extension that is read back as it and fits a key" do
      for {content_type, _extensions} <- MIME.known_types(),
          extension = Key.extension(content_type),
          extension != "" do
        assert MIME.from_path("key" <> extension) == content_type
        assert Key.validate("key" <> extension) == :ok
      end
    end
  end

  describe "validate/1" do
    test "accepts generated keys and ordinary paths" do
      for key <- [
            AshStorage.generate_key(),
            "a",
            "org-1/covers/3f9a.png",
            "tenant_42/a/b/c/d",
            ".hidden/a..b",
            "A-Z_a.z/0-9",
            "-leading/_underscore/.dot",
            @max
          ] do
        assert Key.validate(key) == :ok, "expected #{inspect(key)} to be valid"
      end
    end

    test "rejects every shape the rules name, with the reason and the value" do
      for {key, reason} <- [
            {nil, :not_a_binary},
            {:key, :not_a_binary},
            {~c"key", :not_a_binary},
            {["a", "b"], :not_a_binary},
            {"", :empty},
            {@max <> "a", :too_long},
            {<<"a", 0xFF, "b">>, :invalid_character},
            {"a\0b", :invalid_character},
            {"a\nb", :invalid_character},
            {"a\r\nb", :invalid_character},
            {"a\tb", :invalid_character},
            {"a\x7Fb", :invalid_character},
            {"a\u0085b", :invalid_character},
            {"a\\b", :invalid_character},
            {"..\\..\\b", :invalid_character},
            {"a b", :invalid_character},
            {"a~b", :invalid_character},
            {"a%20b", :invalid_character},
            {"a?b", :invalid_character},
            {"a#b", :invalid_character},
            {"été.png", :invalid_character},
            {"日本語", :invalid_character},
            {"a\u00A0b", :invalid_character},
            {"a\n", :invalid_character},
            {"../é", :invalid_character},
            {"/a b", :invalid_character},
            {"/", :absolute},
            {"/a", :absolute},
            {"//a", :absolute},
            {"a/", :trailing_slash},
            {"a//b", :empty_segment},
            {".", :dot_segment},
            {"./a", :dot_segment},
            {"a/./b", :dot_segment},
            {"a/.", :dot_segment},
            {"..", :parent_segment},
            {"../a", :parent_segment},
            {"a/../b", :parent_segment},
            {"a/..", :parent_segment},
            {"a//../b", :parent_segment},
            {"a.", :trailing_dot},
            {"a./b", :trailing_dot},
            {".hidden/...", :trailing_dot}
          ] do
        # a key that is not a string is not put in the error
        expected = %AshStorage.Error.Invalid{reason: reason, key: if(is_binary(key), do: key)}

        assert Key.validate(key) == {:error, expected},
               "expected #{inspect(key)} to be rejected as #{inspect(reason)}"
      end
    end

    test "accepts exactly the bytes A-Z, a-z, 0-9, `.`, `_`, `-` and `/`" do
      allowed = Enum.concat([?A..?Z, ?a..?z, ?0..?9, [?., ?_, ?-, ?/]])

      for byte <- 0..255 do
        key = "a" <> <<byte>> <> "b"

        expected =
          if byte in allowed,
            do: :ok,
            else: {:error, %AshStorage.Error.Invalid{reason: :invalid_character, key: key}}

        assert Key.validate(key) == expected, "byte #{byte}"
      end
    end
  end

  describe "validate_lookup/1" do
    test "accepts valid keys, and keys that were storable before the rules existed" do
      for key <- [
            "org-1/covers/3f9a.png",
            "back\\slash.png",
            "C:\\fakepath\\photo.png",
            "a//b",
            "a/./b",
            "a/",
            "a..b/...",
            <<"a", 0xFF, "b">>,
            "a\u0085b",
            "with space/é.png",
            "a~b?c#d%20",
            @max <> @max
          ] do
        assert Key.validate_lookup(key) == :ok, "expected #{inspect(key)} to be accepted"
      end
    end

    test "rejects what could reach outside the store" do
      for {key, reason} <- [
            {nil, :not_a_binary},
            {"", :empty},
            {"a\0b", :invalid_character},
            {"a\nb", :invalid_character},
            {"a\x7Fb", :invalid_character},
            {"/etc/passwd", :absolute},
            {"\\\\host\\share", :absolute},
            {"..", :parent_segment},
            {"../a", :parent_segment},
            {"a/../b", :parent_segment},
            {"a/..", :parent_segment},
            {"..\\a", :parent_segment},
            {"a\\..\\b", :parent_segment}
          ] do
        assert Key.validate_lookup(key) ==
                 {:error, %AshStorage.Error.Invalid{reason: reason, key: key}},
               "expected #{inspect(key)} to be rejected as #{inspect(reason)}"
      end
    end
  end

  describe "validate_tenant/1" do
    test "accepts a tenant that is one valid segment" do
      for tenant <- [
            "org-1",
            "42",
            "org_acme",
            "a.b",
            "A.b-c_d",
            "0b0c1d9e-8f55-4c7b-9a0c-3d0a2a1f6f11"
          ] do
        assert Key.validate_tenant(tenant) == :ok
      end
    end

    test "rejects a tenant that contains a separator or breaks a key rule" do
      for {tenant, reason} <- [
            {"a/b", :separator},
            {"/a", :separator},
            {"a/", :separator},
            {"../a", :separator},
            {"..", :parent_segment},
            {".", :dot_segment},
            {"a\\b", :invalid_character},
            {"a\nb", :invalid_character},
            {"org:123", :invalid_character},
            {"jane@example.com", :invalid_character},
            {"Acme Corp", :invalid_character},
            {"été", :invalid_character},
            {"a~b", :invalid_character},
            {"acme.", :trailing_dot},
            {"", :empty},
            {@max <> "a", :too_long},
            {nil, :not_a_binary}
          ] do
        assert Key.validate_tenant(tenant) ==
                 {:error, %AshStorage.Error.Invalid{reason: {:tenant, reason}, key: nil}},
               "expected tenant #{inspect(tenant)} to be rejected as #{inspect(reason)}"
      end
    end
  end
end
