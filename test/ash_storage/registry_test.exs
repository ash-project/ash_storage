# Markers under the namespace that do not count: one whose attachment
# resource does not exist, and one whose attachment resource names another
# blob resource
defmodule AshStorage.Registry.Attachments.AshStorage.RegistryTest.Missing do
  @moduledoc false
  def attachment_resource, do: AshStorage.RegistryTest.Missing
  def blob_resource, do: AshStorage.RegistryTest.Blob
end

defmodule AshStorage.Registry.Attachments.AshStorage.RegistryTest.Moved do
  @moduledoc false
  def attachment_resource, do: AshStorage.Test.Attachment
  def blob_resource, do: AshStorage.RegistryTest.Blob
end

defmodule AshStorage.RegistryTest.Resources do
  @moduledoc false
  # Defines an ETS blob resource and an attachment resource over it. Hosts
  # name their record type as "host".
  defmacro blob(module) do
    quote do
      defmodule unquote(module) do
        @moduledoc false
        use Ash.Resource,
          domain: AshStorage.Test.OpenDomain,
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshStorage.BlobResource]

        ets do
          private? true
        end

        blob do
        end

        services do
          service :test, {AshStorage.Service.Test, []}
        end

        attributes do
          uuid_primary_key :id
        end
      end
    end
  end

  defmacro attachment(module, blob, opts \\ []) do
    domain = Keyword.get(opts, :domain, AshStorage.Test.OpenDomain)
    host = Keyword.get(opts, :host)
    host_entry = if host, do: quote(do: host("host", unquote(host)))

    quote do
      defmodule unquote(module) do
        @moduledoc false
        use Ash.Resource,
          domain: unquote(domain),
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshStorage.AttachmentResource]

        ets do
          private? true
        end

        attachment do
          blob_resource(unquote(blob))
          unquote(host_entry)
        end

        attributes do
          uuid_primary_key :id
        end
      end
    end
  end

  defmacro host(module, blob, attachment) do
    quote do
      defmodule unquote(module) do
        @moduledoc false
        use Ash.Resource,
          domain: AshStorage.Test.OpenDomain,
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshStorage]

        ets do
          private? true
        end

        storage do
          service(:test)
          blob_resource(unquote(blob))
          attachment_resource(unquote(attachment))
          has_one_attached(:file)
        end

        attributes do
          uuid_primary_key :id
        end

        actions do
          defaults [:read, :destroy, create: []]
        end
      end
    end
  end
end

defmodule AshStorage.RegistryTest do
  # How a blob resource finds its attachment resources: through the marker
  # module each attachment resource defines, among the loaded modules and on
  # the code path
  use ExUnit.Case, async: false

  alias AshStorage.Registry

  require AshStorage.RegistryTest.Resources, as: Resources

  Resources.blob(__MODULE__.Blob)
  Resources.attachment(__MODULE__.Attachment, AshStorage.RegistryTest.Blob)
  # Without a domain. ETS would warn that its identity is not checked; the
  # registry does not look at the data layer.
  defmodule NoDomainAttachment do
    @moduledoc false
    use Ash.Resource,
      domain: nil,
      data_layer: Ash.DataLayer.Simple,
      extensions: [AshStorage.AttachmentResource]

    attachment do
      blob_resource(AshStorage.RegistryTest.Blob)
    end

    attributes do
      uuid_primary_key :id
    end
  end

  # Each test that unloads a marker has a blob resource of its own
  Resources.blob(__MODULE__.GuardBlob)

  Resources.attachment(__MODULE__.GuardAttachment, AshStorage.RegistryTest.GuardBlob,
    host: AshStorage.RegistryTest.GuardHost
  )

  Resources.host(
    __MODULE__.GuardHost,
    AshStorage.RegistryTest.GuardBlob,
    AshStorage.RegistryTest.GuardAttachment
  )

  Resources.blob(__MODULE__.DiskBlob)
  Resources.blob(__MODULE__.CompiledBlob)

  defp markers(modules) do
    Enum.filter(
      modules,
      &String.starts_with?(Atom.to_string(&1), "Elixir.AshStorage.Registry.Attachments.")
    )
  end

  defp unload(module) do
    :code.purge(module)
    :code.delete(module)
    :code.purge(module)
    refute :erlang.module_loaded(module)
  end

  # Compiles an attachment resource over `blob` into a new directory, which
  # is not on the code path, and returns the directory
  defp compile_attachment(module, blob) do
    dir =
      Path.join(System.tmp_dir!(), "ash_storage_registry_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    source = Path.join(dir, "attachment.ex")

    File.write!(source, """
    require AshStorage.RegistryTest.Resources
    AshStorage.RegistryTest.Resources.attachment(#{inspect(module)}, #{inspect(blob)})
    """)

    {:ok, _modules, _warnings} = Kernel.ParallelCompiler.compile_to_path([source], dir)
    dir
  end

  describe "the markers of the compiled attachment resources" do
    test "are defined for each one, with both functions, and listed in the application" do
      modules = Application.spec(:ash_storage, :modules)

      attachment_resources =
        Enum.filter(modules, fn module ->
          Code.ensure_loaded?(module) and Ash.Resource.Info.resource?(module) and
            AshStorage.AttachmentResource in Spark.extensions(module)
        end)

      assert AshStorage.Test.Attachment in attachment_resources
      assert AshStorage.Test.PgPolymorphicAttachment in attachment_resources
      assert length(markers(modules)) == length(attachment_resources)

      for resource <- attachment_resources do
        marker = Registry.marker(resource)
        assert marker in modules
        assert marker.attachment_resource() == resource

        assert marker.blob_resource() ==
                 Spark.Dsl.Extension.get_opt(resource, [:attachment], :blob_resource)
      end
    end
  end

  describe "attachment_resources/1" do
    test "returns the compiled attachment resources of a blob resource" do
      assert [AshStorage.Test.PgAttachment, AshStorage.Test.PgPolymorphicAttachment] --
               Registry.attachment_resources(AshStorage.Test.PgBlob) == []

      found = Registry.attachment_resources(AshStorage.Test.Blob)
      assert AshStorage.Test.Attachment in found
      assert AshStorage.Test.PolymorphicAttachment in found
    end

    test "returns the resources of the test file, which have no .beam, in a domain or none" do
      assert :code.where_is_file(~c"#{Registry.marker(__MODULE__.Attachment)}.beam") ==
               :non_existing

      found = Registry.attachment_resources(__MODULE__.Blob)
      assert __MODULE__.Attachment in found
      assert __MODULE__.NoDomainAttachment in found
    end

    test "returns a resource defined at run time in the next call" do
      Code.compile_string("""
      require AshStorage.RegistryTest.Resources

      AshStorage.RegistryTest.Resources.attachment(
        AshStorage.RegistryTest.LateAttachment,
        AshStorage.RegistryTest.Blob
      )
      """)

      assert __MODULE__.LateAttachment in Registry.attachment_resources(__MODULE__.Blob)
    end

    test "reads the code path: a fixture whose marker is not loaded is returned" do
      marker = Registry.marker(AshStorage.Test.PolymorphicAttachment)
      unload(marker)

      assert AshStorage.Test.PolymorphicAttachment in Registry.attachment_resources(
               AshStorage.Test.Blob
             )
    end

    test "ignores a marker whose resource is missing or names another blob resource" do
      found = Registry.attachment_resources(__MODULE__.Blob)
      refute __MODULE__.Missing in found
      refute AshStorage.Test.Attachment in found
    end
  end

  describe "the code path" do
    # The clock is passed in. A read at `t` that is the first in more than a
    # second sets the last read to `t`.
    test "is read again after a second, and only where code loads on demand" do
      first = compile_attachment(__MODULE__.DiskAttachment, __MODULE__.DiskBlob)
      second = compile_attachment(__MODULE__.LaterAttachment, __MODULE__.DiskBlob)
      unload(Registry.marker(__MODULE__.DiskAttachment))
      unload(Registry.marker(__MODULE__.LaterAttachment))

      on_exit(fn ->
        :code.del_path(String.to_charlist(first))
        :code.del_path(String.to_charlist(second))
      end)

      t = System.monotonic_time(:millisecond) + 2_000
      opts = &[now: t + &1, mode: :interactive]

      assert Registry.attachment_resources(__MODULE__.DiskBlob, opts.(0)) == []

      true = :code.add_patha(String.to_charlist(first))
      assert Registry.attachment_resources(__MODULE__.DiskBlob, opts.(500)) == []

      assert Registry.attachment_resources(__MODULE__.DiskBlob, opts.(1_500)) == [
               __MODULE__.DiskAttachment
             ]

      true = :code.add_patha(String.to_charlist(second))

      assert Registry.attachment_resources(__MODULE__.DiskBlob, now: t + 5_000, mode: :embedded) ==
               [__MODULE__.DiskAttachment]
    end

    # What a `recompile` in IEx and the Phoenix reloader do. `@compile
    # {:autoload, true}` is what loads the marker under a compiler that loads
    # modules lazily, from Elixir 1.19 on; before, every module is loaded.
    test "is not needed for a resource compiled to disk in this VM" do
      compile_attachment(__MODULE__.CompiledAttachment, __MODULE__.CompiledBlob)

      assert :erlang.module_loaded(Registry.marker(__MODULE__.CompiledAttachment))

      assert Registry.attachment_resources(__MODULE__.CompiledBlob, mode: :embedded) == [
               __MODULE__.CompiledAttachment
             ]
    end
  end

  describe "the guard before a row is written" do
    test "refuses an attachment resource without its marker, and no row is written" do
      unload(Registry.marker(__MODULE__.GuardAttachment))
      record = Ash.create!(__MODULE__.GuardHost, %{})

      error =
        assert_raise Ash.Error.Unknown, fn ->
          AshStorage.Operations.attach(record, :file, "x", filename: "x")
        end

      assert Exception.message(error) =~
               "#{inspect(__MODULE__.GuardAttachment)} does not define the module " <>
                 "#{inspect(Registry.marker(__MODULE__.GuardAttachment))}, through which its " <>
                 "blob resource finds its rows. Recompile " <>
                 "#{inspect(__MODULE__.GuardAttachment)}."

      assert Ash.read!(__MODULE__.GuardAttachment) == []
    end

    # A host over another blob resource does not compile, so this target is
    # put together by hand
    test "refuses an attachment resource that belongs to another blob resource" do
      record = Ash.create!(__MODULE__.GuardHost, %{})
      {:ok, target} = AshStorage.Pipeline.resolve(__MODULE__.GuardHost, :file)
      target = %{target | attachment_resource: __MODULE__.Attachment}

      error =
        assert_raise ArgumentError, fn ->
          AshStorage.Pipeline.link(record, %{}, target, %AshStorage.Pipeline.Scope{}, [])
        end

      assert Exception.message(error) ==
               "#{inspect(__MODULE__.Attachment)} belongs to the blob resource " <>
                 "#{inspect(__MODULE__.Blob)}, but was used with the blob resource " <>
                 "#{inspect(__MODULE__.GuardBlob)}. A host's `blob_resource` has to be the one " <>
                 "its `attachment_resource` names."
    end
  end
end
