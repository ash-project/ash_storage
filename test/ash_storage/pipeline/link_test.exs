defmodule AshStorage.Pipeline.LinkTest do
  use AshStorage.StorageCase, async: false

  alias AshStorage.Pipeline
  alias AshStorage.Pipeline.{Scope, Source}
  alias AshStorage.Test.{Blob, Post}

  setup do
    %{post: Ash.create!(Post, %{title: "link"})}
  end

  defp target!(name) do
    {:ok, target} = Pipeline.resolve(Post, name)
    target
  end

  defp blob!(target, content) do
    {:ok, blob, :stored} = Pipeline.store(Source.new(content), target, %Scope{}, nil)
    blob
  end

  defp rows(post, target) do
    {:ok, rows} = Pipeline.attachments(post, target, %Scope{})
    rows
  end

  describe "has_many" do
    test "linking the same blob twice keeps one row", %{post: post} do
      target = target!(:documents)
      blob = blob!(target, "one")

      assert {:ok, %{attachment: first, marked: [], kept?: false}} =
               Pipeline.link(post, blob, target, %Scope{}, [])

      assert {:ok, %{attachment: second, marked: [], kept?: true}} =
               Pipeline.link(post, blob, target, %Scope{}, [])

      assert first.id == second.id
      assert [_] = rows(post, target)
    end

    test "two blobs get two rows", %{post: post} do
      target = target!(:documents)

      {:ok, _} = Pipeline.link(post, blob!(target, "one"), target, %Scope{}, [])
      {:ok, _} = Pipeline.link(post, blob!(target, "two"), target, %Scope{}, [])

      assert [_, _] = rows(post, target)
    end
  end

  describe "has_one" do
    test "linking a second blob removes the first row and marks its blob", %{post: post} do
      target = target!(:cover_image)
      first = blob!(target, "one")
      second = blob!(target, "two")

      {:ok, _} = Pipeline.link(post, first, target, %Scope{}, [])

      assert {:ok, %{attachment: attachment, marked: [%{state: :purging} = marked]}} =
               Pipeline.link(post, second, target, %Scope{}, [])

      assert marked.id == first.id
      assert [%{id: id, blob_id: blob_id}] = rows(post, target)
      assert {id, blob_id} == {attachment.id, second.id}
      assert Ash.get!(Blob, first.id).state == :purging
    end

    test "linking the blob that is already linked keeps its row", %{post: post} do
      target = target!(:cover_image)
      blob = blob!(target, "one")

      {:ok, %{attachment: first, kept?: false}} = Pipeline.link(post, blob, target, %Scope{}, [])

      assert {:ok, %{attachment: again, marked: [], kept?: true}} =
               Pipeline.link(post, blob, target, %Scope{}, [])

      assert again.id == first.id
      assert [_] = rows(post, target)
    end
  end

  describe "the blob's row" do
    test "a blob that is :purging by the time it is linked is refused", %{post: post} do
      target = target!(:cover_image)
      blob = blob!(target, "late")
      {:ok, _} = AshStorage.Pipeline.Purge.mark(blob, %Scope{})

      assert {:error, :blob_not_found} = Pipeline.link(post, blob, target, %Scope{}, [])
      assert rows(post, target) == []
    end

    test "is read again where rows cannot be locked" do
      target = target!(:cover_image)
      blob = blob!(target, "fresh")
      {:ok, _} = AshStorage.Pipeline.Purge.mark(blob, %Scope{})

      assert {:ok, %{state: :purging}} = AshStorage.Pipeline.Lock.blob(blob, %Scope{})
    end
  end
end
