defmodule AshStorage.ServicesTest do
  # Changes the application's configuration
  use ExUnit.Case, async: false

  alias AshStorage.Error.{Invalid, UnknownService}
  alias AshStorage.Services

  defmodule Blob do
    @moduledoc false
    use Ash.Resource,
      otp_app: :ash_storage,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage.BlobResource]

    ets do
      private? true
    end

    services do
      service :local, {AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}
      service :primary
      service :archive, {AshStorage.Service.Test, name: :archive}
    end

    attributes do
      uuid_primary_key :id
    end
  end

  # Declares a service only in the configuration
  defmodule OtherBlob do
    @moduledoc false
    use Ash.Resource,
      otp_app: :ash_storage,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage.BlobResource]

    ets do
      private? true
    end

    services do
      service :primary
    end

    attributes do
      uuid_primary_key :id
    end
  end

  # Passes every call on to the service its `:inner` option names
  defmodule Passing do
    @moduledoc false
    use AshStorage.Service

    @impl true
    def capabilities(ctx) do
      case inner(ctx) do
        {:ok, {module, inner_ctx}} -> module.capabilities(inner_ctx)
        {:error, _} -> []
      end
    end

    @impl true
    def upload(key, source, ctx), do: call(ctx, & &1.upload(key, source, &2))

    @impl true
    def stream(key, ctx, opts), do: call(ctx, & &1.stream(key, &2, opts))

    @impl true
    def head(key, ctx), do: call(ctx, & &1.head(key, &2))

    @impl true
    def delete(key, ctx), do: call(ctx, & &1.delete(key, &2))

    defp call(ctx, fun) do
      with {:ok, {module, inner_ctx}} <- inner(ctx), do: fun.(module, inner_ctx)
    end

    defp inner(ctx), do: Services.child(ctx, Keyword.fetch!(ctx.service_opts, :inner))
  end

  # Services that name each other: :a and :b each other, :itself itself, and
  # the Mirror :mirror the service :back, which names the Mirror
  defmodule CycleBlob do
    @moduledoc false
    use Ash.Resource,
      otp_app: :ash_storage,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage.BlobResource]

    ets do
      private? true
    end

    services do
      service :store, {AshStorage.Service.Test, name: :services_cycle}
      service :a, {AshStorage.ServicesTest.Passing, inner: :b}
      service :b, {AshStorage.ServicesTest.Passing, inner: :a}
      service :itself, {AshStorage.ServicesTest.Passing, inner: :itself}
      service :mirror, {AshStorage.Service.Mirror, primary: :store, mirrors: [:back]}
      service :back, {AshStorage.ServicesTest.Passing, inner: :mirror}
    end

    attributes do
      uuid_primary_key :id
    end
  end

  setup do
    on_exit(fn ->
      Application.delete_env(:ash_storage, Blob)
      Application.delete_env(:ash_storage, OtherBlob)
    end)
  end

  defp configure(resource, services),
    do: Application.put_env(:ash_storage, resource, services: services)

  describe "names/1" do
    test "lists the declared names in order" do
      assert Services.names(Blob) == [:local, :primary, :archive]
    end
  end

  describe "fetch/3" do
    test "gives a definition from the services section" do
      assert Services.fetch(Blob, :local) ==
               {:ok, {AshStorage.Service.Disk, root: "priv/storage", base_url: "/storage"}}
    end

    test "a definition in the configuration replaces the one in the section whole" do
      configure(Blob, local: {AshStorage.Service.Disk, root: "/srv/files"})

      assert Services.fetch(Blob, :local) ==
               {:ok, {AshStorage.Service.Disk, root: "/srv/files"}}
    end

    test "reads the configuration on each call" do
      configure(Blob, primary: {AshStorage.Service.Test, name: :one})
      assert {:ok, {_, [name: :one]}} = Services.fetch(Blob, :primary)

      configure(Blob, primary: {AshStorage.Service.Test, name: :two})
      assert {:ok, {_, [name: :two]}} = Services.fetch(Blob, :primary)
    end

    test "gives a definition from the configuration alone" do
      configure(OtherBlob, primary: {AshStorage.Service.Test, []})

      assert Services.fetch(OtherBlob, :primary) == {:ok, {AshStorage.Service.Test, []}}
      assert Services.fetch!(OtherBlob, :primary) == {AshStorage.Service.Test, []}
    end

    test "a name the blob resource does not declare is unknown" do
      configure(Blob, elsewhere: {AshStorage.Service.Test, []})

      for name <- [:elsewhere, :nothing] do
        assert Services.fetch(Blob, name) ==
                 {:error, %UnknownService{blob_resource: Blob, name: name, reason: :not_declared}}
      end
    end

    test "a declared name with no definition anywhere is unknown" do
      assert {:error, %UnknownService{name: :primary, reason: :not_defined} = error} =
               Services.fetch(Blob, :primary)

      assert Exception.message(error) =~ ":primary is declared but not defined"

      assert_raise UnknownService, fn -> Services.fetch!(Blob, :primary) end
    end

    test "a name given as text is the declared name of that text" do
      assert {:ok, {AshStorage.Service.Test, name: :archive}} = Services.fetch(Blob, "archive")
    end

    test "text that names nothing stays text, and no atom is made from it" do
      name = "never_an_atom_#{System.unique_integer([:positive])}"

      assert {:error, %UnknownService{name: ^name, reason: :not_declared}} =
               Services.fetch(Blob, name)

      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end

    test "a module's name as text is not a declared name" do
      assert {:error, %UnknownService{reason: :not_declared}} =
               Services.fetch(Blob, "Elixir.AshStorage.Service.Disk")
    end

    test "a definition in the configuration that is not a tuple is invalid" do
      configure(Blob, primary: AshStorage.Service.Test)

      assert {:error, %Invalid{service: :primary, reason: :invalid_definition}} =
               Services.fetch(Blob, :primary)
    end
  end

  describe "validate!/1" do
    test "passes when every declared name has a definition" do
      configure(Blob, primary: {AshStorage.Service.Test, []})
      configure(OtherBlob, primary: {AshStorage.Service.Test, []})

      assert Services.validate!(Blob) == :ok
      assert Services.validate!([Blob, OtherBlob]) == :ok
    end

    test "reports a declared name with no definition" do
      message = raises(Blob)
      assert message =~ "#{inspect(Blob)}: :primary is declared without a definition"
      assert message =~ "`config :ash_storage, #{inspect(Blob)}` has no definition"
    end

    test "reports a configured name the blob resource does not declare" do
      configure(Blob, primary: {AshStorage.Service.Test, []}, typo: {AshStorage.Service.Test, []})

      assert raises(Blob) =~
               "the configuration defines :typo, which the blob resource does not declare"
    end

    test "reports a definition that is not a {module, options} tuple" do
      configure(Blob, primary: AshStorage.Service.Test)
      assert raises(Blob) =~ ":primary is not defined as a `{module, options}` tuple"

      configure(Blob, primary: {AshStorage.Service.Test, [:not, :a, :keyword]})
      assert raises(Blob) =~ "the options of :primary are not a keyword list"
    end

    test "reports a module that cannot be loaded" do
      configure(Blob, primary: {AshStorage.Service.Missing, []})

      assert raises(Blob) =~
               ":primary names AshStorage.Service.Missing, which cannot be loaded"
    end

    test "reports a configuration that is not a keyword list" do
      configure(Blob, %{primary: {AshStorage.Service.Test, []}})
      assert raises(Blob) =~ "the configuration's `services` is not a keyword list"

      configure(Blob, [{"primary", {AshStorage.Service.Test, []}}])
      assert raises(Blob) =~ "the configuration's `services` is not a keyword list"

      configure(Blob, [:primary])
      assert raises(Blob) =~ "the configuration's `services` is not a keyword list"
    end

    test "reports every problem of every blob resource in one message" do
      configure(Blob,
        primary: {AshStorage.Service.Missing, []},
        typo: {AshStorage.Service.Test, []}
      )

      message = raises([Blob, OtherBlob])

      assert message =~ "#{inspect(Blob)}: :primary names AshStorage.Service.Missing"
      assert message =~ "#{inspect(Blob)}: the configuration defines :typo"
      assert message =~ "#{inspect(OtherBlob)}: :primary is declared without a definition"
    end

    test "prints no option value, whatever the problem" do
      secret = [secret_access_key: "very-secret"]

      for {services, problem} <- [
            {[primary: {AshStorage.Service.Missing, secret}], "cannot be loaded"},
            {[primary: {AshStorage.Service.Test, []}, typo: {AshStorage.Service.Test, secret}],
             "does not declare"},
            {[primary: secret], "is not defined as a `{module, options}` tuple"},
            {[primary: {AshStorage.Service.Test, secret, :extra}],
             "is not defined as a `{module, options}` tuple"},
            {[primary: {AshStorage.Service.Test, ["very-secret" | secret]}],
             "are not a keyword list"},
            {[{"primary", {AshStorage.Service.Test, secret}}], "is not a keyword list of names"},
            {%{primary: {AshStorage.Service.Test, secret}}, "is not a keyword list of names"}
          ] do
        configure(Blob, services)
        message = raises(Blob)

        assert message =~ problem
        refute message =~ "very-secret"
      end
    end
  end

  describe "services that name each other" do
    # Without the refusal these calls would not end
    @describetag timeout: 5_000

    setup do
      AshStorage.Service.Test.reset!(name: :services_cycle)
      :ok
    end

    test "child/2 refuses a name that is already being resolved" do
      ctx = context(:a)

      assert {:ok, {Passing, %{service: :b, parents: [:a]} = b_ctx}} = Services.child(ctx, :b)

      assert {:error, %Invalid{service: :b, operation: :resolve, reason: {:service_cycle, "a"}}} =
               Services.child(b_ctx, :a)

      assert {:error, %Invalid{service: :a, reason: {:service_cycle, "a"}}} =
               Services.child(ctx, :a)

      assert {:ok, {AshStorage.Service.Test, %{parents: [:b, :a]}}} =
               Services.child(b_ctx, :store)
    end

    test "validate!/1 returns for wrappers that name each other" do
      assert Services.validate!(CycleBlob) == :ok
    end

    test "a wrapper that cannot resolve its inner service grants nothing" do
      for name <- [:a, :itself, :back], do: assert(Passing.capabilities(context(name)) == [])
    end

    test "an upload through a cycle is an error, and stores nothing" do
      for name <- [:a, :itself] do
        assert {:error, %Invalid{reason: {:service_cycle, _}}} =
                 Passing.upload(
                   "file.txt",
                   AshStorage.Test.Helpers.source("hello"),
                   context(name)
                 )
      end

      # The Mirror stores in :store first, then fails at :back and removes it again
      assert {:error, %Invalid{reason: {:service_cycle, "mirror"}}} =
               AshStorage.Service.Mirror.upload(
                 "file.txt",
                 AshStorage.Test.Helpers.source("hello"),
                 context(:mirror)
               )

      assert AshStorage.Service.Test.list_keys(name: :services_cycle) == []
    end
  end

  defp context(name) do
    {:ok, {_module, opts}} = Services.fetch(CycleBlob, name)
    AshStorage.Service.Context.new(opts, service: name, blob_resource: CycleBlob)
  end

  defp raises(resources) do
    error = assert_raise ArgumentError, fn -> Services.validate!(resources) end
    Exception.message(error)
  end
end
