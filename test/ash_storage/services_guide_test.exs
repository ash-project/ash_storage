defmodule AshStorage.ServicesGuideTest do
  # The examples of the "Services" guide, taken from the guide itself: its
  # resources and modules are compiled, its configuration is read, and its
  # conformance modules run the suite on its services
  use ExUnit.Case, async: false

  @guide Path.expand("../../documentation/topics/services.md", __DIR__)
  @external_resource @guide

  @blocks ~r/```elixir\n(.*?)```/s
          |> Regex.scan(File.read!(@guide), capture: :all_but_first)
          |> List.flatten()
          |> Enum.map(&String.replace(&1, "MyApp.", "AshStorage.ServicesGuideTest."))
          |> Enum.map(&String.replace(&1, "AshPostgres.DataLayer", "Ash.DataLayer.Ets"))

  @modules Enum.filter(@blocks, &String.starts_with?(&1, "defmodule "))
  @configs Enum.filter(@blocks, &String.starts_with?(&1, "config "))

  defmodule Storage do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered? true
    end
  end

  defmodule Cipher do
    @moduledoc false
    # Stands in for the encryption the guide leaves to the reader: a header,
    # then the bytes reversed
    def encrypt(plaintext), do: "enc:" <> reverse(plaintext)
    def decrypt("enc:" <> ciphertext), do: reverse(ciphertext)
    def plaintext_size(size), do: size - 4

    defp reverse(binary),
      do: binary |> :binary.bin_to_list() |> Enum.reverse() |> :binary.list_to_bin()
  end

  # Compiled while this file loads, so that the guide's conformance modules
  # are among the modules the run has
  for block <- @modules, do: Code.compile_string(block, @guide)

  alias AshStorage.ServicesGuideTest.Storage.{
    Blob,
    EncryptedBlob,
    EncryptedService,
    FolderService,
    MirroredBlob,
    TenantBlob
  }

  setup do
    on_exit(fn ->
      Application.delete_env(:my_app, Blob)
      Application.delete_env(:my_app, EncryptedBlob)
    end)
  end

  defp configure! do
    [config] = @configs
    path = Path.join(System.tmp_dir!(), "services_guide_config.exs")
    File.write!(path, "import Config\n" <> config)
    on_exit(fn -> File.rm(path) end)

    for {app, entries} <- Config.Reader.read!(path), {key, value} <- entries do
      Application.put_env(app, key, value)
    end
  end

  test "every block of the guide is a module or a configuration" do
    assert length(@modules) + length(@configs) == length(@blocks)
    assert length(@configs) == 1
  end

  test "a name is defined in the section, or in the configuration" do
    assert {:ok, {AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}} =
             AshStorage.Services.fetch(Blob, :local)

    assert {:error, %AshStorage.Error.UnknownService{reason: :not_defined}} =
             AshStorage.Services.fetch(Blob, :primary)

    configure!()

    assert {:ok, {AshStorage.Service.S3, [bucket: "acme", region: "eu-west-1"]}} =
             AshStorage.Services.fetch(Blob, :primary)
  end

  test "the application's start checks the definitions" do
    assert_raise ArgumentError, ~r/primary/, fn ->
      AshStorage.ServicesGuideTest.Application.start(:normal, [])
    end

    configure!()
    assert {:ok, pid} = AshStorage.ServicesGuideTest.Application.start(:normal, [])
    Supervisor.stop(pid)
  end

  test "options from the tenant are merged over the fixed ones" do
    assert {:ok, {AshStorage.Service.S3, opts}} =
             AshStorage.Services.fetch(TenantBlob, :primary, tenant: "north")

    assert opts[:bucket] == "acme-north"
    assert opts[:region] == "eu-west-1"
    refute Keyword.has_key?(opts, :tenant_opts)

    assert {:error, %AshStorage.Error.Invalid{reason: :tenant_required}} =
             AshStorage.Services.fetch(TenantBlob, :primary)

    AshStorage.Services.validate!(TenantBlob)
  end

  test "the Mirror names its children" do
    assert {:ok, {AshStorage.Service.Mirror, primary: :primary, mirrors: [:backup]}} =
             AshStorage.Services.fetch(MirroredBlob, :durable)

    AshStorage.Services.validate!(MirroredBlob)
  end

  test "the Mirror takes no direct uploads, though its children do" do
    {:ok, {mirror, opts}} = AshStorage.Services.fetch(MirroredBlob, :durable)
    ctx = AshStorage.Service.Context.new(opts, service: :durable, blob_resource: MirroredBlob)
    refute AshStorage.Pipeline.Service.granted?(mirror, ctx, :direct_upload)

    for name <- [:primary, :backup] do
      {:ok, {child, opts}} = AshStorage.Services.fetch(MirroredBlob, name)
      ctx = AshStorage.Service.Context.new(opts, service: name, blob_resource: MirroredBlob)
      assert AshStorage.Pipeline.Service.granted?(child, ctx, :direct_upload), inspect(name)
    end
  end

  test "the guide's conformance modules run the suite on its services" do
    for module <- [
          AshStorage.ServicesGuideTest.Storage.FolderServiceTest,
          AshStorage.ServicesGuideTest.Storage.EncryptedServiceTest
        ] do
      tests = module.__ex_unit__().tests
      assert length(tests) == length(AshStorage.Service.Conformance.checks())
      assert Enum.all?(tests, & &1.tags[:tmp_dir])
    end
  end

  @tag :tmp_dir
  test "the wrapping service stores ciphertext through the service it names", %{tmp_dir: root} do
    Application.put_env(:my_app, EncryptedBlob, services: [files: {FolderService, root: root}])
    AshStorage.Services.validate!(EncryptedBlob)

    assert {:ok, {EncryptedService, opts}} = AshStorage.Services.fetch(EncryptedBlob, :encrypted)

    ctx =
      AshStorage.Service.Context.new(opts, service: :encrypted, blob_resource: EncryptedBlob)

    assert {:ok, %{}} =
             EncryptedService.upload("a.txt", AshStorage.Service.Source.new("secret"), ctx)

    assert File.read!(Path.join(root, "a.txt")) == "enc:terces"
    assert {:ok, %{byte_size: 6, checksum: nil}} = EncryptedService.head("a.txt", ctx)
    assert {:ok, ["secret"]} = EncryptedService.stream("a.txt", ctx, [])
  end

  test "the wrapping service keeps the inner state under \"inner\" and hands it back" do
    Application.put_env(:my_app, EncryptedBlob,
      services: [files: {AshStorage.Test.StatefulService, name: :services_guide_inner}]
    )

    ctx =
      AshStorage.Service.Context.new([inner: :files],
        service: :encrypted,
        blob_resource: EncryptedBlob
      )

    key = "guide/#{System.unique_integer([:positive])}.txt"

    assert {:ok, %{state: %{"inner" => %{"stored_as" => ^key}} = state}} =
             EncryptedService.upload(key, AshStorage.Service.Source.new("data"), ctx)

    assert {:ok, _} = EncryptedService.head(key, %{ctx | state: state})
    assert AshStorage.Test.StatefulService.seen(:head, key) == %{"stored_as" => key}
  end
end
