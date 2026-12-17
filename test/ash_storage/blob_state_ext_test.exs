defmodule AshStorage.BlobStateExtTest do
  # An extension's state on a blob, through AshStorage.BlobState
  use AshStorage.StorageCase, async: false

  alias AshStorage.{BlobState, Operations}
  alias AshStorage.Test.Blob

  setup do
    post = Ash.create!(AshStorage.Test.AnalyzablePost, %{title: "state"})

    {:ok, %{blob: blob}} =
      Operations.attach(post, :document, "one", filename: "a.txt", content_type: "text/plain")

    %{blob: blob}
  end

  test "a namespace is written, read and removed", %{blob: blob} do
    assert :error = BlobState.fetch_ext(blob, "encryption")

    assert {:ok, blob} =
             BlobState.update_ext(blob, "encryption", fn state ->
               assert state == %{}
               Map.put(state, "key_id", "k1")
             end)

    assert {:ok, %{"key_id" => "k1"}} = BlobState.fetch_ext(blob, "encryption")
    assert {:ok, %{"key_id" => "k1"}} = BlobState.fetch_ext(blob, :encryption)
    assert Ash.get!(Blob, blob.id).ash_storage["ext"] == %{"encryption" => %{"key_id" => "k1"}}

    assert {:ok, blob} = BlobState.update_ext(blob, :encryption, fn _ -> nil end)
    assert :error = BlobState.fetch_ext(blob, "encryption")
    refute Map.has_key?(Ash.get!(Blob, blob.id).ash_storage, "ext")
  end

  test "namespaces are apart from each other and from the library's state", %{blob: blob} do
    analyzers = blob.ash_storage["analyzers"]

    {:ok, _} = BlobState.update_ext(blob, "one", fn _ -> %{"a" => 1} end)
    # from the copy without the first namespace: the row is read again
    {:ok, blob} =
      BlobState.update_ext(blob, "two", fn state ->
        assert state == %{}
        %{"b" => [true, nil, 2.5, %{"c" => "d"}]}
      end)

    assert {:ok, %{"a" => 1}} = BlobState.fetch_ext(blob, "one")
    assert {:ok, %{"b" => [true, nil, 2.5, %{"c" => "d"}]}} = BlobState.fetch_ext(blob, "two")
    assert blob.ash_storage["analyzers"] == analyzers
    assert blob.ash_storage["v"] == 1

    {:ok, blob} = BlobState.update_ext(blob, "one", fn _ -> nil end)
    assert :error = BlobState.fetch_ext(blob, "one")
    assert {:ok, _} = BlobState.fetch_ext(blob, "two")
  end

  test "a name must be lowercase letters, digits and underscores", %{blob: blob} do
    for name <- ["", "Encryption", "1st", "has-dash", "a.b", "enc\n", :"enc\n", :Foo, nil, 1] do
      assert_raise ArgumentError, fn -> BlobState.fetch_ext(blob, name) end
      assert_raise ArgumentError, fn -> BlobState.update_ext(blob, name, fn s -> s end) end
    end

    assert :error = BlobState.fetch_ext(blob, "layer_2")
  end

  test "the state must be a map with string keys and plain values", %{blob: blob} do
    for value <- [
          %{a: 1},
          %{"a" => :atom},
          %{"a" => {1, 2}},
          [1],
          "x",
          %{"a" => %{b: 1}},
          %{"a" => <<255>>}
        ] do
      assert_raise ArgumentError, ~r/plain values/, fn ->
        BlobState.update_ext(blob, "bad", fn _ -> value end)
      end
    end

    refute Map.has_key?(Ash.get!(Blob, blob.id).ash_storage, "ext")
  end

  test "a refusal says what is wrong, without any part of the value", %{blob: blob} do
    for {value, why} <- [
          {%{"key" => {:wrapped, "TOPSECRET"}}, "got a value that is a tuple"},
          {%{"key" => <<255, "TOPSECRET">>}, "got a string that is not valid UTF-8"},
          {[key: "TOPSECRET"], "got a list, not a map"}
        ] do
      error =
        assert_raise ArgumentError, fn ->
          BlobState.update_ext(blob, "bad", fn _ -> value end)
        end

      assert Exception.message(error) =~ why
      refute Exception.message(error) =~ "TOPSECRET"
    end
  end

  test "a blob whose ash_storage is not loaded has no namespace to read", %{blob: blob} do
    blob = %{blob | ash_storage: %Ash.NotLoaded{field: :ash_storage, type: :attribute}}
    assert :error = BlobState.fetch_ext(blob, "encryption")
  end
end
