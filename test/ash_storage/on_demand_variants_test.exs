defmodule AshStorage.OnDemandVariantsTest do
  # A host with a variant generated on demand compiles only where the
  # attachment's URLs go through the application, as declared. Not async:
  # what a compile prints is read from the shared standard error
  use ExUnit.Case, async: false

  import AshStorage.Test.CompileError

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      hosts: [
        {"default", AshStorage.OnDemandVariantsTest.Default},
        {"options", AshStorage.OnDemandVariantsTest.Options},
        {"declared", AshStorage.OnDemandVariantsTest.Declared},
        {"block", AshStorage.OnDemandVariantsTest.Block},
        {"many", AshStorage.OnDemandVariantsTest.Many},
        {"overridden", AshStorage.OnDemandVariantsTest.Overridden},
        {"section", AshStorage.OnDemandVariantsTest.Section},
        {"nourlservice", AshStorage.OnDemandVariantsTest.NoUrlService},
        {"bothfaults", AshStorage.OnDemandVariantsTest.BothFaults},
        {"onattachment", AshStorage.OnDemandVariantsTest.OnAttachment},
        {"insection", AshStorage.OnDemandVariantsTest.InSection},
        {"oversection", AshStorage.OnDemandVariantsTest.OverSection},
        {"eager", AshStorage.OnDemandVariantsTest.Eager}
      ],
      base_url: "/blobs",
      services: [no_url: {AshStorage.Test.NoUrlService, []}]
  end

  # A blob resource with the trigger an `:oban` variant needs
  defmodule ObanStorage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      data_layer: :postgres,
      host: AshStorage.OnDemandVariantsTest.Oban,
      oban: [triggers: [:generate_variant]]
  end

  defp module(name), do: Module.concat(__MODULE__, name)

  # Compiles a host with the `storage` entries given, over `storage`;
  # returns what the compile printed
  defp compile(name, entries, storage \\ Storage),
    do: compile(host(module(name), entries, storage: storage))

  # The compile fails with the error, and defines no module
  defp refused(name, entries) do
    error = compile_error(host(module(name), entries, storage: Storage))
    refute Code.ensure_loaded?(module(name))
    error
  end

  @message "variant :thumb of :avatar is generated on demand, which needs the " <>
             "attachment's URLs to go through the application. Either declare " <>
             "`serve_through :app` (on the attachment or in the `storage` section) and " <>
             "mount `AshStorage.Plug.Blobs`, or generate the variant when the file is " <>
             "attached, with `generate: :eager` or `generate: :oban`."

  describe "a variant generated on demand, where the URLs point at the service" do
    for {name, label, variant} <- [
          {Options, "with options",
           "variant :thumb, {AshStorage.Test.UppercaseVariant, size: 1}, generate: :on_demand"},
          {Declared, "without options",
           "variant :thumb, AshStorage.Test.UppercaseVariant, generate: :on_demand"},
          {Block, "in a block",
           "variant :thumb, AshStorage.Test.UppercaseVariant do\n generate :on_demand\n end"}
        ] do
      test "does not compile, #{label}" do
        error =
          refused(unquote(name), """
          has_one_attached :avatar do
            #{unquote(variant)}
          end
          """)

        assert Exception.message(error) =~ @message
        assert error.path == [:storage, :has_one_attached, :avatar, :variant, :thumb]
      end
    end

    test "does not compile on a has_many_attached" do
      error =
        refused(Many, """
        has_many_attached :avatar do
          variant :thumb, AshStorage.Test.UppercaseVariant, generate: :on_demand
        end
        """)

      assert Exception.message(error) =~ @message
      assert error.path == [:storage, :has_many_attached, :avatar, :variant, :thumb]
    end

    test "does not compile where the attachment says `:service` under the section's `:app`" do
      error =
        refused(Overridden, """
        serve_through :app

        has_one_attached :avatar do
          serve_through :service
          variant :thumb, AshStorage.Test.UppercaseVariant, generate: :on_demand
        end
        """)

      assert Exception.message(error) =~ @message
    end

    test "does not compile where the section says `:service`" do
      error =
        refused(Section, """
        serve_through :service

        has_many_attached :avatar do
          variant :thumb, AshStorage.Test.UppercaseVariant, generate: :on_demand
        end
        """)

      assert Exception.message(error) =~ @message
    end

    test "does not compile on a service without `:url`: only what is declared counts" do
      # the attachment's URLs would go through the application at run time,
      # where the blob resource has a `base_url` and the service gives no URL
      error =
        refused(NoUrlService, """
        has_one_attached :avatar do
          service :no_url
          variant :thumb, AshStorage.Test.UppercaseVariant, generate: :on_demand
        end
        """)

      assert Exception.message(error) =~ @message
    end

    test "is named after an `:oban` variant without its trigger" do
      error =
        refused(BothFaults, """
        has_one_attached :avatar do
          variant :thumb, AshStorage.Test.UppercaseVariant, generate: :on_demand
          variant :later, AshStorage.Test.UppercaseVariant, generate: :oban
        end
        """)

      refute Exception.message(error) =~ "generated on demand"
      assert Exception.message(error) =~ "generate_variant"
    end
  end

  describe "compiles, and prints nothing, as the message advises" do
    for {name, label, storage} <- [
          {OnAttachment, "`serve_through :app` on the attachment",
           """
           has_one_attached :avatar do
             serve_through :app
             variant :thumb, AshStorage.Test.UppercaseVariant, generate: :on_demand
           end
           """},
          {InSection, "`serve_through :app` in the section",
           """
           serve_through :app

           has_one_attached :avatar do
             variant :thumb, AshStorage.Test.UppercaseVariant, generate: :on_demand
           end

           has_many_attached :photos do
             variant :thumb, AshStorage.Test.UppercaseVariant, generate: :on_demand
           end
           """},
          {OverSection, "`:app` on the attachment over the section's `:service`",
           """
           serve_through :service

           has_many_attached :avatar do
             serve_through :app
             variant :thumb, AshStorage.Test.UppercaseVariant, generate: :on_demand
           end
           """},
          {Default, "no `generate`, which is `:eager`",
           """
           has_one_attached :avatar do
             variant :thumb, AshStorage.Test.UppercaseVariant
           end
           """},
          {Eager, "`generate: :eager`",
           """
           has_one_attached :avatar do
             variant :thumb, AshStorage.Test.UppercaseVariant, generate: :eager
           end

           has_many_attached :photos do
             variant :thumb, AshStorage.Test.UppercaseVariant do
               generate :eager
             end
           end
           """}
        ] do
      test "with #{label}" do
        assert compile(unquote(name), unquote(storage)) == ""
        assert Code.ensure_loaded?(module(unquote(name)))
      end
    end

    test "with `generate: :oban` and the blob resource's trigger" do
      entries = """
      has_one_attached :avatar do
        variant :thumb, AshStorage.Test.UppercaseVariant, generate: :oban
      end
      """

      assert compile(Oban, entries, ObanStorage) == ""
      assert Code.ensure_loaded?(module(Oban))
    end
  end
end
