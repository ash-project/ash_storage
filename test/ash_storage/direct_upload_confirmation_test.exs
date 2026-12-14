defmodule AshStorage.DirectUploadConfirmationTest do
  # When a direct upload is attached, what the service stored is compared
  # with what was declared, and an upload that does not match is removed
  use AshStorage.StorageCase, async: false

  import ExUnit.CaptureLog
  import AshStorage.Test.Helpers, only: [prepared_blob!: 2, signed_id: 3, source: 1]

  alias AshStorage.Operations
  alias AshStorage.Service.Context
  alias AshStorage.Service.Test, as: Store

  # The test service, whose `head/2` reports what the test puts in the
  # process over what it found, and whose `delete/2` fails when asked to
  defmodule ConfirmService do
    @moduledoc false
    use AshStorage.Test.DelegatingService

    @impl true
    def head(key, ctx) do
      with {:ok, head} <- AshStorage.Service.Test.head(key, ctx) do
        {:ok, Map.merge(head, Process.get(:reported, %{}))}
      end
    end

    @impl true
    def delete(key, ctx) do
      if Process.get(:delete_fails),
        do: {:error, %AshStorage.Error.Unavailable{operation: :delete, key: key, reason: 503}},
        else: AshStorage.Service.Test.delete(key, ctx)
    end
  end

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      host: AshStorage.DirectUploadConfirmationTest.Host,
      services: [confirm: {AshStorage.DirectUploadConfirmationTest.ConfirmService, []}]
  end

  defmodule Host do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service :confirm
      blob_resource AshStorage.DirectUploadConfirmationTest.Storage.Blob
      attachment_resource AshStorage.DirectUploadConfirmationTest.Storage.Attachment

      has_one_attached :doc, max_size: 10, content_types: ["text/plain", "image/png"]
      has_one_attached :strict, max_size: 5, content_types: ["text/plain"]
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :destroy, create: []]

      update :attach_doc_blob do
        require_atomic? false
        argument :doc_blob_id, :string, allow_nil?: true
        change attach_blob(:doc, argument: :doc_blob_id)
      end

      update :attach_strict_blob do
        require_atomic? false
        argument :strict_blob_id, :string, allow_nil?: true
        change attach_blob(:strict, argument: :strict_blob_id)
      end
    end
  end

  alias __MODULE__.{Host, Storage}

  @data "hello"
  @md5 @data |> :erlang.md5() |> Base.encode64()

  defp prepare!(opts \\ []) do
    {:ok, upload} =
      Operations.prepare_direct_upload(
        Host,
        :doc,
        Keyword.merge(
          [filename: "h.txt", content_type: "text/plain", byte_size: byte_size(@data)],
          opts
        )
      )

    {upload, prepared_blob!(upload, Storage.Blob)}
  end

  # What a client stores under the blob's key, whatever its target said
  defp store!(blob, data), do: {:ok, _} = Store.upload(blob.key, source(data), Context.new([]))

  defp attach(blob, name \\ :doc) do
    Host
    |> Ash.create!(%{})
    |> Ash.Changeset.for_update(:"attach_#{name}_blob", %{
      :"#{name}_blob_id" => signed_id(blob, Host, name)
    })
    |> Ash.update()
  end

  defp row(blob) do
    case Ash.get(Storage.Blob, blob.id, action: :read_blobs, authorize?: false) do
      {:ok, row} -> row
      {:error, _} -> nil
    end
  end

  defp invalid_argument!(result) do
    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.InvalidArgument{} = error]}} =
             result

    error
  end

  # A pending row as a version that did not record the declared size wrote
  # it: `byte_size: 0` when none was declared, and no `"upload"` entry
  defp earlier_row!(data) do
    key = AshStorage.generate_key()
    {:ok, _} = Store.upload(key, source(data), Context.new([]))

    Ash.Seed.seed!(Storage.Blob, %{
      key: key,
      filename: "h.txt",
      content_type: "text/plain",
      byte_size: 0,
      service_name: "confirm",
      state: :pending
    })
  end

  defp stored_row!(data, attrs) do
    key = AshStorage.generate_key()
    {:ok, _} = Store.upload(key, source(data), Context.new([]))

    Ash.Seed.seed!(
      Storage.Blob,
      Map.merge(
        %{key: key, filename: "h.txt", content_type: "text/plain", service_name: "confirm"},
        Map.put(attrs, :state, :stored)
      )
    )
  end

  describe "an upload that matches" do
    test "is attached, and its row stored with the size the service reports" do
      {upload, blob} = prepare!(checksum: "md5:" <> @md5)
      :ok = Store.put_direct(upload, @data)

      assert {:ok, _} = attach(blob)
      assert %{state: :stored, byte_size: 5, checksum: "md5:" <> @md5} = row(blob)
    end

    test "compares the content type without case and parameters" do
      {upload, blob} = prepare!(content_type: "Text/Plain; charset=utf-8")
      :ok = Store.put_direct(upload, @data)
      Process.put(:reported, %{content_type: "text/plain"})

      assert {:ok, _} = attach(blob)
    end

    test "is not compared by type when the service reports none" do
      {upload, blob} = prepare!()
      :ok = Store.put_direct(upload, @data)
      Process.put(:reported, %{content_type: nil})

      assert {:ok, _} = attach(blob)
    end
  end

  describe "an upload that does not match" do
    test "of another size is refused, its object deleted and its row left pending" do
      {_upload, blob} = prepare!()
      store!(blob, "hello!")

      error = invalid_argument!(attach(blob))
      assert error.field == :doc_blob_id
      assert error.message == "does not match the upload that was prepared"
      assert error.vars == [reason: :byte_size, expected: 5, actual: 6]

      assert %{state: :pending, byte_size: 5} = row(blob)
      refute Store.exists?(blob.key)
    end

    test "is followed by the right file to the same target, attached by the same signed id" do
      {upload, blob} = prepare!()
      store!(blob, "hello!")
      assert invalid_argument!(attach(blob)).vars[:reason] == :byte_size

      :ok = Store.put_direct(upload, @data)
      assert {:ok, _} = attach(blob)
      assert %{state: :stored, byte_size: 5} = row(blob)
    end

    test "of a size the service cannot tell is refused" do
      {upload, blob} = prepare!()
      :ok = Store.put_direct(upload, @data)
      Process.put(:reported, %{byte_size: nil})

      assert invalid_argument!(attach(blob)).vars == [
               reason: :byte_size,
               expected: 5,
               actual: nil
             ]

      assert %{state: :pending} = row(blob)
      refute Store.exists?(blob.key)
    end

    test "of another content type is refused, its object deleted and its row left pending" do
      {upload, blob} = prepare!()
      :ok = Store.put_direct(upload, @data)
      Process.put(:reported, %{content_type: "image/png"})

      assert invalid_argument!(attach(blob)).vars == [
               reason: :content_type,
               expected: "text/plain",
               actual: "image/png"
             ]

      assert %{state: :pending} = row(blob)
      refute Store.exists?(blob.key)
    end

    test "with another checksum is a ChecksumMismatch, its object deleted and its row left pending" do
      {_upload, blob} = prepare!(checksum: "md5:" <> @md5)
      store!(blob, "HELLO")

      assert {:error, %Ash.Error.Invalid{errors: [%AshStorage.Error.ChecksumMismatch{} = error]}} =
               attach(blob)

      assert %{algorithm: :md5, expected: @md5} = error
      assert %{state: :pending} = row(blob)
      refute Store.exists?(blob.key)
    end

    test "that the service reports as not of the kind its targets store is refused" do
      {upload, blob} = prepare!(checksum: "md5:" <> @md5)
      :ok = Store.put_direct(upload, @data)
      Process.put(:reported, %{mismatch: {:blob_type, "BlockBlob", "PageBlob"}})

      assert invalid_argument!(attach(blob)).vars == [
               reason: :blob_type,
               expected: "BlockBlob",
               actual: "PageBlob"
             ]

      assert %{state: :pending} = row(blob)
      refute Store.exists?(blob.key)
    end

    test "whose object cannot be deleted is refused, and the failure is logged" do
      {_upload, blob} = prepare!()
      store!(blob, "hello!")
      Process.put(:delete_fails, true)

      log = capture_log(fn -> assert {:error, _} = attach(blob) end)

      assert log =~ "could not delete the upload of the blob"
      assert %{state: :pending} = row(blob)
      assert Store.exists?(blob.key)
    end
  end

  test "a refused upload's row, and what was sent to its key since, is swept after the grace period" do
    {_upload, blob} = prepare!()
    store!(blob, "hello!")
    assert invalid_argument!(attach(blob)).vars[:reason] == :byte_size

    # the target takes another file while it is valid
    store!(blob, "hello?")

    # not before the grace period has passed
    assert {:ok, %{unattached: 0}} = Operations.sweep(Storage.Blob)
    assert %{state: :pending} = row(blob)

    past = DateTime.add(DateTime.utc_now(), -49 * 3600, :second)
    Ash.Seed.update!(row(blob), %{inserted_at: past, updated_at: past})

    assert {:ok, %{unattached: 1, purged: 1}} = Operations.sweep(Storage.Blob)
    assert row(blob) == nil
    refute Store.exists?(blob.key)
  end

  test "an upload that has not arrived fails with NotFound and keeps its row pending" do
    {upload, blob} = prepare!()

    assert {:error, %Ash.Error.Invalid{errors: [%AshStorage.Error.NotFound{}]}} = attach(blob)
    assert %{state: :pending} = row(blob)

    # once it arrives, the same signed id attaches it
    :ok = Store.put_direct(upload, @data)
    assert {:ok, _} = attach(blob)
  end

  describe "a pending row prepared before the size was declared" do
    test "is attached, and gets the size the service reports" do
      blob = earlier_row!(@data)

      assert {:ok, _} = attach(blob)
      assert %{state: :stored, byte_size: 5} = row(blob)
    end

    test "is refused over the attachment's limit, its object deleted and its row left pending" do
      blob = earlier_row!("hello world")

      assert invalid_argument!(attach(blob)).vars == [rule: :max_size, max: 10, byte_size: 11]
      assert %{state: :pending} = row(blob)
      refute Store.exists?(blob.key)
    end
  end

  describe "a stored blob" do
    test "is never removed when it is refused" do
      blob =
        stored_row!(@data, %{byte_size: 5, checksum: "md5:" <> Base.encode64(:erlang.md5("x"))})

      assert {:error, _} = attach(blob)
      assert %{state: :stored} = row(blob)
      assert Store.exists?(blob.key)
    end

    test "without a size is held to the limit by the size the service reports" do
      assert {:ok, _} = attach(stored_row!(@data, %{byte_size: nil}))

      blob = stored_row!("hello world", %{byte_size: nil})

      assert invalid_argument!(attach(blob)).vars == [rule: :max_size, max: 10, byte_size: 11]
      assert %{state: :stored} = row(blob)
      assert Store.exists?(blob.key)
    end
  end

  # The example of the guide, on this host's action
  defp attach_doc(post, signed_id) do
    post
    |> Ash.Changeset.for_update(:attach_doc_blob, %{doc_blob_id: signed_id})
    |> Ash.update()
    |> case do
      {:ok, post} ->
        {:ok, post}

      # the upload was deleted: send the right file to the same target
      {:error, %Ash.Error.Invalid{errors: [%AshStorage.Error.ChecksumMismatch{}]}} ->
        {:error, :send_again}

      {:error,
       %Ash.Error.Invalid{errors: [%Ash.Error.Changes.InvalidArgument{vars: vars}]} = error} ->
        if vars[:reason],
          do: {:error, :send_again},
          else: {:error, error}

      {:error, error} ->
        {:error, error}
    end
  end

  test "the guide's example tells an upload that was deleted from other refusals" do
    post = Ash.create!(Host, %{})

    for {opts, data} <- [{[], "hello!"}, {[checksum: "md5:" <> @md5], "HELLO"}] do
      {upload, blob} = prepare!(opts)
      store!(blob, data)

      assert attach_doc(post, signed_id(blob, Host, :doc)) == {:error, :send_again}
      assert %{state: :pending} = row(blob)

      # the right file, to the same target, by the same signed id
      :ok = Store.put_direct(upload, @data)
      assert {:ok, _} = attach_doc(post, signed_id(blob, Host, :doc))
    end

    # over the limit
    blob = earlier_row!("hello world")
    assert {:error, %Ash.Error.Invalid{}} = attach_doc(post, signed_id(blob, Host, :doc))

    assert {:error, %Ash.Error.Invalid{}} = attach_doc(post, "not an id")
  end

  describe "a blob prepared for one attachment and attached to a stricter one" do
    test "of a type the other does not take is refused, and kept" do
      {upload, blob} = prepare!(content_type: "image/png")
      :ok = Store.put_direct(upload, @data)

      assert invalid_argument!(attach(blob, :strict)).vars[:rule] == :content_types
      assert %{state: :pending} = row(blob)
      assert {:ok, _} = attach(blob)
    end

    test "over the other's limit by its declared size is refused before the service is asked, and kept" do
      {upload, blob} = prepare!(byte_size: 6)
      :ok = Store.put_direct(upload, "hello!")
      Process.put(:reported, %{mismatch: {:asked, nil, nil}})

      assert invalid_argument!(attach(blob, :strict)).vars == [
               rule: :max_size,
               max: 5,
               byte_size: 6
             ]

      assert %{state: :pending} = row(blob)
      assert Store.exists?(blob.key)

      Process.delete(:reported)
      assert {:ok, _} = attach(blob)
    end
  end
end
