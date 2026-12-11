defmodule AshStorage.Service.ConformanceTaggedTest do
  # The suite with a tag, which ConformanceChecksTest below reads back; defined
  # first, so that it exists before any of those tests runs
  use AshStorage.Service.Conformance,
    service: {AshStorage.Service.Test, name: :conformance_tagged},
    tags: [:conformance_tagged]
end

defmodule AshStorage.Service.ConformanceChecksTest do
  # Each check fails for a service that breaks its rule, and passes for the
  # test service
  use ExUnit.Case, async: true

  alias AshStorage.Service.Conformance
  alias AshStorage.Test.BrokenServices, as: Broken
  alias AshStorage.Test.Helpers

  @base_url "http://test.local/conformance_checks"

  defp run(check, module, opts \\ []) do
    Conformance.run(
      check,
      [service: {module, name: :conformance_checks, base_url: @base_url}] ++ opts
    )
  end

  @fetch [fetch: &Helpers.fetch_test_url/1]

  # {check, broken service, what the failure says, options of the suite}
  @cases [
    {:capabilities, Broken.UnknownGrant, "grants unknown names: [:teleport]", []},
    {:capabilities, Broken.UrlWithoutCallback, "grants :url without url/3", []},
    {:round_trip, Broken.ChangedBytes, "gave other bytes than were uploaded", []},
    {:round_trip, Broken.ListChunks, "yielded something other than binaries", []},
    {:state, Broken.AtomKeyedState, "does not survive JSON", []},
    {:state, Broken.ExtraResultKey, "keys besides :state: [:etag]", []},
    {:head, Broken.WrongSize, "head/2 of", []},
    {:head, Broken.WrongChecksum, "head/2 of", []},
    {:transit, Broken.NoVerification, "upload/3 of a source that does not match", []},
    {:missing, Broken.BareMissing, "head returned {:error, :not_found}, not an AshStorage.Error",
     []},
    {:delete, Broken.KeepsDeleted, "stream of a missing key returned {:ok", []},
    {:direct_upload, Broken.MapTarget, "not an AshStorage.DirectUpload.Target", []},
    {:direct_upload, Broken.ListHeaders, "headers or fields that are not maps of strings", []},
    {:direct_upload, Broken.BadExpiry, ~s(an :expires_at of "tomorrow"), []},
    {:direct_upload, Broken.BadAlgorithm, "a :checksum_algorithm of :crc32", []},
    {:transit, Broken.LeavesRefused, "head of a missing key returned {:ok", []},
    {:round_trip, Broken.DropsEmpty, "stream failed", []},
    {:missing, Broken.UnavailableMissing,
     "head of a missing key returned {:error, %AshStorage.Error.Unavailable", []},
    {:missing, Broken.NotFoundDelete, "delete failed", []},
    {:missing, Broken.DeleteOkTuple, "delete/2 returned {:ok, :deleted}, not :ok", []},
    {:delete, Broken.DeleteOkTuple, "delete/2 returned {:ok, :deleted}, not :ok", []},
    {:delete, Broken.NotFoundDelete, "delete failed: {:error, %AshStorage.Error.NotFound", []},
    {:url, Broken.PlainKeysUrl, "answered 404", @fetch},
    {:direct_upload, Broken.PlainKeysTarget,
     "direct_upload failed: {:error, %AshStorage.Error.Invalid", []},
    {:url, Broken.DropsContentType, "answered with content-type", @fetch},
    {:range, Broken.PastEnd, "with range {10, nil} gave", []},
    {:url, Broken.EmptyUrl, ~s(returned {:ok, ""}), []},
    {:url, Broken.OtherKeyUrl, "answered 404", @fetch},
    {:url, Broken.DropsDisposition, "for :attachment answered with content-disposition", @fetch},
    {:range, Broken.IgnoresRange, "with range {0, 3} gave", []}
  ]

  for {check, module, message, opts} <- @cases do
    @check check
    @module module
    @message message
    @opts opts

    test "#{check} fails for #{inspect(module)}" do
      assert {:error, description} = run(@check, @module, @opts)
      assert description =~ @message
      assert :ok == run(@check, AshStorage.Service.Test, @opts)
    end
  end

  test "the URL check compares the fetched body with the bytes" do
    other_body = fn url ->
      {:ok, response} = Helpers.fetch_test_url(url)
      {:ok, %{response | body: "other bytes"}}
    end

    assert {:error, description} = run(:url, AshStorage.Service.Test, fetch: other_body)
    assert description =~ "is not the bytes that were uploaded"
  end

  test "a :service function of one argument gets the test's context" do
    service = fn %{root_name: name} -> {AshStorage.Service.Test, name: name} end
    assert :ok = Conformance.run(:missing, [service: service], %{root_name: :conformance_ctx})
  end

  test "name: reaches the service's context" do
    assert :ok = run(:missing, Broken.NameRecording, name: :recorded)
    assert_received {:conformance_name, :recorded}
  end

  test "tags: become tags of each of the suite's tests" do
    tests = AshStorage.Service.ConformanceTaggedTest.__ex_unit__().tests
    assert length(tests) == length(Conformance.checks())
    assert Enum.all?(tests, &(&1.tags[:conformance_tagged] == true))
  end

  test "every check has a service that fails it" do
    checked = @cases |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()
    assert checked == Conformance.checks() |> Keyword.keys() |> Enum.sort()
  end

  test "a check whose capability is not granted is skipped" do
    for {check, capability} <- [url: :url, range: :range, direct_upload: :direct_upload] do
      assert {:skip, ^capability} = run(check, Broken.NoCapabilities)
    end
  end

  test "verifies_in_transit: false leaves the refusal check out, and it runs by default" do
    assert {:skip, :verifies_in_transit} =
             run(:transit, Broken.NoVerification, verifies_in_transit: false)

    assert {:error, _} = run(:transit, Broken.NoVerification)
  end

  test "use refuses an unknown option and a missing :service" do
    assert_raise ArgumentError, ~r/unknown options .*:servcie/, fn ->
      Code.eval_quoted(
        quote do
          defmodule UnknownOption do
            use AshStorage.Service.Conformance, servcie: {AshStorage.Service.Test, []}
          end
        end
      )
    end

    assert_raise ArgumentError, ~r/needs a `:service` option/, fn ->
      Code.eval_quoted(
        quote do
          defmodule NoService do
            use AshStorage.Service.Conformance, tags: [:x]
          end
        end
      )
    end
  end
end
