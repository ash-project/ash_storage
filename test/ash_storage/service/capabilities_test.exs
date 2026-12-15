defmodule AshStorage.Service.CapabilitiesTest do
  # Changes the application's configuration
  use AshStorage.StorageCase, async: false

  alias AshStorage.Error.Unsupported
  alias AshStorage.Operations
  alias AshStorage.Service.Context
  alias AshStorage.Test.{Blob, ConfigurablePost}

  defmodule GrantsUnknown do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def capabilities(_ctx), do: [:direct_upload, :teleport]
  end

  defmodule GrantsWithoutCallback do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def capabilities(_ctx), do: [:direct_upload]
  end

  defmodule NoCapabilities do
    @moduledoc false
    def upload(_key, _source, _ctx), do: {:ok, %{}}
  end

  defmodule NoHead do
    @moduledoc false
    def capabilities(_ctx), do: []
    def upload(_key, _data, _ctx), do: :ok
  end

  # grants :url without url/3
  defmodule NoUrl do
    @moduledoc false
    def capabilities(_ctx), do: [:url]
    def head(_key, _ctx), do: {:ok, %{byte_size: 0, checksum: nil, content_type: nil}}
  end

  defmodule NotAList do
    @moduledoc false
    use AshStorage.Test.StubService

    @impl true
    def capabilities(_ctx), do: :all
  end

  defmodule CheckedBlob do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage.BlobResource]

    ets do
      private? true
    end

    services do
      service :fine, {AshStorage.Service.Test, []}
      service :unknown, {AshStorage.Service.CapabilitiesTest.GrantsUnknown, []}
      service :without, {AshStorage.Service.CapabilitiesTest.GrantsWithoutCallback, []}
      service :none, {AshStorage.Service.CapabilitiesTest.NoCapabilities, []}
      service :headless, {AshStorage.Service.CapabilitiesTest.NoHead, []}
      service :not_a_list, {AshStorage.Service.CapabilitiesTest.NotAList, []}
      service :no_url, {AshStorage.Service.CapabilitiesTest.NoUrl, []}
    end

    attributes do
      uuid_primary_key :id
    end
  end

  setup do
    on_exit(fn -> Application.delete_env(:ash_storage, Blob) end)
  end

  test "a capability outside the set raises, naming the module" do
    error =
      assert_raise ArgumentError, fn ->
        AshStorage.Pipeline.Service.capabilities(GrantsUnknown, Context.new([]))
      end

    assert error.message =~ inspect(GrantsUnknown)
    assert error.message =~ ":teleport"
  end

  test "a capabilities/1 that does not return a list raises, naming the module" do
    error =
      assert_raise ArgumentError, fn ->
        AshStorage.Pipeline.Service.capabilities(NotAList, Context.new([]))
      end

    assert error.message =~ "#{inspect(NotAList)}.capabilities/1 returned :all, not a list"
  end

  test "the bundled services grant :direct_upload where they take direct uploads" do
    ctx = Context.new([])

    assert [:direct_upload, :logical_checksum, :range, :serve_by_key, :url, :url_disposition] ==
             AshStorage.Service.Test.capabilities(ctx)

    assert [:direct_upload, :logical_checksum, :range, :serve_by_key, :url] ==
             AshStorage.Service.S3.capabilities(ctx)

    assert [:direct_upload, :logical_checksum, :range, :serve_by_key, :url] ==
             AshStorage.Service.AzureBlob.capabilities(ctx)

    assert [:logical_checksum, :range, :serve_by_key] == AshStorage.Service.Disk.capabilities(ctx)
    # a context without a blob resource names no children
    assert [] == AshStorage.Service.Mirror.capabilities(ctx)
  end

  @tag :tmp_dir
  test "prepare_direct_upload/3 on Disk is Unsupported and writes no row", %{tmp_dir: root} do
    Application.put_env(:ash_storage, Blob,
      services: [configurable: {AshStorage.Service.Disk, root: root, base_url: "/files"}]
    )

    before = Ash.read!(Blob, action: :read_blobs, authorize?: false)

    assert {:error,
            %Unsupported{
              service: :configurable,
              operation: :direct_upload,
              capability: :direct_upload
            }} =
             Operations.prepare_direct_upload(ConfigurablePost, :avatar,
               filename: "a.txt",
               byte_size: 5
             )

    assert Ash.read!(Blob, action: :read_blobs, authorize?: false) == before
  end

  test "prepare_direct_upload/3 on Azure with a configured SAS token is Unsupported and writes no row" do
    Application.put_env(:ash_storage, Blob,
      services: [
        configurable:
          {AshStorage.Service.AzureBlob,
           account: "myaccount",
           container: "uploads",
           account_key: Base.encode64("key"),
           sas_token: "sv=2020-12-06&sp=racwd&sig=abc123"}
      ]
    )

    before = Ash.read!(Blob, action: :read_blobs, authorize?: false)

    assert {:error,
            %Unsupported{
              service: :configurable,
              operation: :direct_upload,
              capability: :direct_upload
            }} =
             Operations.prepare_direct_upload(ConfigurablePost, :avatar,
               filename: "a.txt",
               byte_size: 5
             )

    assert Ash.read!(Blob, action: :read_blobs, authorize?: false) == before
  end

  test "prepare_direct_upload/3 on a Mirror is Unsupported" do
    assert {:error, %Unsupported{service: :mirrored, capability: :direct_upload}} =
             Operations.prepare_direct_upload(ConfigurablePost, :mirrored_avatar,
               filename: "a.txt",
               byte_size: 5
             )
  end

  test "validate!/1 reports a module without capabilities/1 or head/2, a grant that is not a list, an unknown grant, and a grant without its callback" do
    error = assert_raise ArgumentError, fn -> AshStorage.Services.validate!(CheckedBlob) end

    assert error.message =~
             ":none names #{inspect(NoCapabilities)}, which does not export capabilities/1"

    assert error.message =~ ":headless names #{inspect(NoHead)}, which does not export head/2"

    assert error.message =~
             ":not_a_list names #{inspect(NotAList)}, whose capabilities/1 returned :all, not a list"

    assert error.message =~
             ":unknown names #{inspect(GrantsUnknown)}, whose capabilities/1 grants :teleport"

    assert error.message =~
             ":without names #{inspect(GrantsWithoutCallback)}, which grants :direct_upload without direct_upload/3"

    assert error.message =~ ":no_url names #{inspect(NoUrl)}, which grants :url without url/3"

    refute error.message =~ ":fine"
  end
end
