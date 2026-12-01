defmodule AshStorage.Plug.SignedRequestTest do
  use ExUnit.Case, async: true

  import AshStorage.Test.SignedUrls
  import Plug.Test

  alias AshStorage.Plug.SignedRequest

  def secret do
    send(self(), :secret_called)
    "mfa-secret"
  end

  describe "init/1" do
    test "accepts no secret and every secret form" do
      for secret <- [nil, "s", ["new", "old"], &__MODULE__.secret/0, {__MODULE__, :secret, []}] do
        assert %{secret: ^secret, max_lifetime_seconds: nil} =
                 SignedRequest.init(secret: secret)
      end

      assert %{max_lifetime_seconds: 600} =
               SignedRequest.init(secret: "s", max_lifetime_seconds: 600)
    end

    test "rejects other secrets without naming the value" do
      for secret <- ["", [], ["hunter2", 1], 123, fn x -> x end] do
        error = assert_raise ArgumentError, fn -> SignedRequest.init(secret: secret) end
        assert Exception.message(error) =~ ":secret"
        refute Exception.message(error) =~ "hunter2"
      end
    end

    test "rejects an invalid :max_lifetime_seconds, and one without a secret" do
      for max <- [0, -1, "60", 1.5] do
        assert_raise ArgumentError, ~r/:max_lifetime_seconds/, fn ->
          SignedRequest.init(secret: "s", max_lifetime_seconds: max)
        end
      end

      assert_raise ArgumentError, ~r/requires the :secret option/, fn ->
        SignedRequest.init(max_lifetime_seconds: 600)
      end
    end

    test "does not call a function or MFA secret, and its result can be escaped" do
      for secret <- [&__MODULE__.secret/0, {__MODULE__, :secret, []}] do
        mount = SignedRequest.init(secret: secret, max_lifetime_seconds: 60)

        assert Macro.escape(mount)
        refute_received :secret_called
      end
    end
  end

  describe "verify/3" do
    @secret "signed-request-secret-32bytes!!!!"
    @key "secret.txt"

    defp verify(path, opts),
      do: SignedRequest.verify(conn(:get, path), @key, SignedRequest.init(opts))

    test "accepts a valid token and returns its claims" do
      assert {:ok, %{"s" => @key}} = verify(signed_path(@key, @secret), secret: @secret)
      assert {:ok, %{"s" => @key}} = verify(crafted_path(@key, @secret), secret: @secret)
    end

    test "rejects missing, altered, expired and foreign tokens" do
      for {description, path} <- rejected_paths(@key, @secret) do
        assert {:error, _} = verify(path, secret: @secret), "expected an error for #{description}"
      end
    end

    test "an unsigned mount accepts every request and ignores a token" do
      for path <- ["/" <> @key, "/" <> @key <> "?token=garbage", signed_path(@key, "other")] do
        assert {:ok, :unsigned} = verify(path, [])
      end
    end

    test "a list of secrets accepts URLs signed with any of them" do
      path = signed_path(@key, "old-secret")

      assert {:ok, _} = verify(path, secret: ["new-secret", "old-secret"])
      assert {:error, _} = verify(path, secret: ["new-secret"])
    end

    test "a function or MFA secret is called for each request" do
      path = signed_path(@key, "mfa-secret")

      for secret <- [&__MODULE__.secret/0, {__MODULE__, :secret, []}] do
        assert {:ok, _} = verify(path, secret: secret)
        assert_received :secret_called
      end
    end

    test ":max_lifetime_seconds rejects longer-lived URLs" do
      path = signed_path(@key, @secret, expires_in: 3600)

      assert {:error, _} = verify(path, secret: @secret, max_lifetime_seconds: 600)
      assert {:ok, _} = verify(path, secret: @secret, max_lifetime_seconds: 3600)
    end
  end
end
