defmodule AshStorage.Service.UrlOptionsTest do
  use ExUnit.Case, async: true

  doctest AshStorage.Service.UrlOptions

  alias AshStorage.Service.UrlOptions

  describe "content_disposition/1" do
    test "a name outside ASCII is sent in both forms" do
      options = %UrlOptions{disposition: :attachment, filename: "Grüße 100%.pdf"}

      assert UrlOptions.content_disposition(options) ==
               ~s(attachment; filename="Gr__e 100_.pdf"; ) <>
                 "filename*=UTF-8''Gr%C3%BC%C3%9Fe%20100%25.pdf"
    end

    test "quotes and path separators are removed" do
      options = %UrlOptions{disposition: :inline, filename: ~s(../a"b\\c/d.txt)}

      assert UrlOptions.content_disposition(options) == ~s(inline; filename="..abcd.txt")
    end

    test "a name that is left empty is not sent" do
      options = %UrlOptions{disposition: :attachment, filename: ~s("/")}
      assert UrlOptions.content_disposition(options) == "attachment"
    end
  end
end
