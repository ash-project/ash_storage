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
    # Stands in for the encryption the guide leaves to the reader, and hides
    # nothing: a header, then the bytes XORed with the file's key repeated.
    # A file's key is wrapped by XORing it with its key id, repeated
    def generate_key, do: :crypto.strong_rand_bytes(8)
    def encrypt(plaintext, key), do: "enc:" <> mask(plaintext, key)
    def decrypt("enc:" <> ciphertext, key), do: mask(ciphertext, key)
    def plaintext_size(size), do: size - 4
    def wrap_key(key, key_id), do: mask(key, key_id)
    def unwrap_key(wrapped, key_id), do: mask(wrapped, key_id)

    defp mask(data, key) do
      pads = :binary.copy(key, div(byte_size(data), byte_size(key)) + 1)
      :crypto.exor(data, binary_part(pads, 0, byte_size(data)))
    end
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

    assert {:ok, %{state: %{"key_id" => "2026-12", "file_key" => wrapped} = state}} =
             EncryptedService.upload("a.txt", AshStorage.Service.Source.new("secret"), ctx)

    file_key = Cipher.unwrap_key(Base.decode64!(wrapped), "2026-12")
    assert File.read!(Path.join(root, "a.txt")) == Cipher.encrypt("secret", file_key)
    refute File.read!(Path.join(root, "a.txt")) =~ "secret"

    ctx = %{ctx | state: state}
    assert {:ok, %{byte_size: 6, checksum: nil}} = EncryptedService.head("a.txt", ctx)
    assert {:ok, ["secret"]} = EncryptedService.stream("a.txt", ctx, [])

    assert {:error, %AshStorage.Error.Invalid{reason: :no_key}} =
             EncryptedService.stream("a.txt", %{ctx | state: nil}, [])
  end

  test "the wrapping service refuses an inner name that is not declared, or its name" do
    for inner <- [:nope, :encrypted, nil] do
      Application.put_env(:my_app, EncryptedBlob,
        services: [encrypted: {EncryptedService, inner: inner, key_id: "2026-12"}]
      )

      error = assert_raise ArgumentError, fn -> AshStorage.Services.validate!(EncryptedBlob) end

      assert error.message =~
               "#{inspect(EncryptedBlob)}: :encrypted needs `:inner` with the name of " <>
                 "another service the blob resource declares"
    end
  end

  @tag :tmp_dir
  test "the wrapping service's state is rewritten with another key", %{tmp_dir: root} do
    Application.put_env(:my_app, EncryptedBlob, services: [files: {FolderService, root: root}])
    {:ok, {_, opts}} = AshStorage.Services.fetch(EncryptedBlob, :encrypted)
    ctx = AshStorage.Service.Context.new(opts, service: :encrypted, blob_resource: EncryptedBlob)

    {:ok, %{state: state}} =
      EncryptedService.upload("a.txt", AshStorage.Service.Source.new("secret"), ctx)

    # The rotation of the guide, on a blob with a state and on one without
    rotate =
      &AshStorage.BlobState.update_service(&1, fn state ->
        EncryptedService.rewrap(state, "2027-06")
      end)

    assert {:ok, blob} = rotate.(seed!("a.txt", %{"v" => 1, "service" => state}))
    rewrapped = AshStorage.Pipeline.State.service(blob)

    assert rewrapped["key_id"] == "2027-06"
    refute rewrapped["file_key"] == state["file_key"]
    assert {:ok, ["secret"]} = EncryptedService.stream("a.txt", %{ctx | state: rewrapped}, [])

    assert {:ok, blob} = rotate.(seed!("b.txt", %{"v" => 1}))
    assert AshStorage.Pipeline.State.service(blob) == nil
  end

  defp seed!(key, ash_storage) do
    Ash.Seed.seed!(EncryptedBlob, %{
      key: key,
      filename: key,
      service_name: "encrypted",
      state: :stored,
      ash_storage: ash_storage
    })
  end

  test "the wrapping service keeps the inner state under \"inner\" and hands it back" do
    Application.put_env(:my_app, EncryptedBlob,
      services: [files: {AshStorage.Test.StatefulService, name: :services_guide_inner}]
    )

    ctx =
      AshStorage.Service.Context.new([inner: :files, key_id: "2026-12"],
        service: :encrypted,
        blob_resource: EncryptedBlob
      )

    key = "guide/#{System.unique_integer([:positive])}.txt"

    assert {:ok, %{state: %{"inner" => %{"stored_as" => ^key}, "file_key" => _} = state}} =
             EncryptedService.upload(key, AshStorage.Service.Source.new("data"), ctx)

    assert {:ok, _} = EncryptedService.head(key, %{ctx | state: state})
    assert AshStorage.Test.StatefulService.seen(:head, key) == %{"stored_as" => key}

    assert {:ok, ["data"]} = EncryptedService.stream(key, %{ctx | state: state}, [])
    assert AshStorage.Test.StatefulService.seen(:download, key) == %{"stored_as" => key}
  end
end
