defmodule AshStorage.BlobStateServiceTest do
  # The state of a blob's service, rewritten through AshStorage.BlobState
  use AshStorage.StorageCase, async: false

  alias AshStorage.{BlobState, Operations}
  alias AshStorage.Pipeline.State
  alias AshStorage.Test.Blob

  setup do
    post = Ash.create!(AshStorage.Test.AnalyzablePost, %{title: "state"})

    {:ok, %{blob: blob}} =
      Operations.attach(post, :document, "one", filename: "a.txt", content_type: "text/plain")

    %{blob: blob}
  end

  defp row(blob), do: Ash.get!(Blob, blob.id, action: :read_blobs, authorize?: false)

  test "gives the function the stored state, not the copy's", %{blob: blob} do
    assert {:ok, written} =
             BlobState.update_service(blob, fn state ->
               assert state == nil
               %{"key_id" => "k1"}
             end)

    assert State.service(written) == %{"key_id" => "k1"}
    assert State.service(row(blob)) == %{"key_id" => "k1"}

    # `blob` still holds no state; the row is read again
    assert {:ok, _} =
             BlobState.update_service(blob, fn state ->
               assert state == %{"key_id" => "k1"}
               %{state | "key_id" => "k2"}
             end)

    assert State.service(row(blob)) == %{"key_id" => "k2"}
  end

  test "the same state writes nothing", %{blob: blob} do
    {:ok, blob} = BlobState.update_service(blob, fn _ -> %{"key_id" => "k1"} end)
    updated_at = row(blob).updated_at

    assert {:ok, same} = BlobState.update_service(blob, & &1)
    assert State.service(same) == %{"key_id" => "k1"}
    assert row(blob).updated_at == updated_at
  end

  test "keeps the analyzers and the extensions' entries", %{blob: blob} do
    {:ok, blob} = BlobState.update_ext(blob, "audit", fn _ -> %{"seen" => true} end)
    before = row(blob).ash_storage

    {:ok, blob} = BlobState.update_service(blob, fn _ -> %{"key_id" => "k1"} end)

    assert row(blob).ash_storage ==
             Map.put(before, "service", %{"key_id" => "k1"})

    assert {:ok, %{"seen" => true}} = BlobState.fetch_ext(blob, "audit")
  end

  test "refuses what is not a map of JSON values, and says why", %{blob: blob} do
    {:ok, blob} = BlobState.update_service(blob, fn _ -> %{"before" => 1} end)

    for {value, why} <- [
          {"k1", "got a string, not a map"},
          {[1], "got a list, not a map"},
          {%{key_id: "k1"}, "got a map with a key that is not a string"},
          {%{"key_id" => :k1}, "got a value that is an atom"},
          {%{"at" => DateTime.utc_now()}, "got a value that is a struct DateTime"},
          {%{"keys" => [%{"k" => {1, 2}}]}, "got a value that is a tuple"},
          {%{"key" => <<255, 1, 2>>}, "got a string that is not valid UTF-8"}
        ] do
      error =
        assert_raise ArgumentError, fn -> BlobState.update_service(blob, fn _ -> value end) end

      assert Exception.message(error) =~ "the state of a service must be a map"
      assert Exception.message(error) =~ why
    end

    assert State.service(row(blob)) == %{"before" => 1}
  end

  test "the message of a refusal holds no part of the value", %{blob: blob} do
    for value <- [
          %{"file_key" => {:wrapped, "TOPSECRET"}},
          %{"file_key" => [file_key: "TOPSECRET"]},
          [file_key: "TOPSECRET"],
          {"TOPSECRET"},
          %{"TOPSECRET" => :atom}
        ] do
      error =
        assert_raise ArgumentError, fn -> BlobState.update_service(blob, fn _ -> value end) end

      refute Exception.message(error) =~ "TOPSECRET"
    end
  end

  test "nil for a blob without a state writes nothing", %{blob: blob} do
    assert State.service(blob) == nil
    updated_at = row(blob).updated_at

    assert {:ok, same} = BlobState.update_service(blob, fn nil -> nil end)
    assert State.service(same) == nil
    assert row(blob).updated_at == updated_at
  end

  test "nil for a blob with a state is refused, and the state stays", %{blob: blob} do
    {:ok, blob} = BlobState.update_service(blob, fn _ -> %{"key_id" => "k1"} end)

    assert_raise ArgumentError, ~r/cannot be replaced with nil/, fn ->
      BlobState.update_service(blob, fn _ -> nil end)
    end

    assert State.service(row(blob)) == %{"key_id" => "k1"}
  end
end
