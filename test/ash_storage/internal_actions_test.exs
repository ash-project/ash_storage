defmodule AshStorage.InternalActionsTest do
  # The actions AshStorage generates on blob and attachment resources: their
  # names, the fallback primary read, the names reserved on a host, and the
  # read action of AshOban triggers on the generated actions.
  use AshStorage.StorageCase, async: false

  alias AshStorage.Operations

  @read_shapes [
    nothing: "",
    defaults: "defaults [:read]",
    named: "read :mine do\n primary? true\n end",
    both: "defaults [:read]\n read :mine do\n primary? true\n end"
  ]

  # The read actions of a compiled resource, as `{name, primary?}`, sorted
  defp reads(resource) do
    resource
    |> Ash.Resource.Info.actions()
    |> Enum.filter(&(&1.type == :read))
    |> Enum.map(&{&1.name, &1.primary?})
    |> Enum.sort()
  end

  describe "the primary read of a blob and an attachment resource" do
    for kind <- [:blob, :attachment],
        {shape, actions} <- @read_shapes do
      @kind kind
      @shape shape
      @actions actions

      test "#{kind} resource declaring #{shape}" do
        resource = compile(@kind, :"#{@shape}_read", actions: @actions)

        generated = if @kind == :blob, do: :read_blobs, else: :read_attachments

        expected =
          case @shape do
            :nothing -> [{generated, false}, read: true]
            :defaults -> [{generated, false}, read: true]
            :named -> [{generated, false}, mine: true]
            :both -> [{generated, false}, mine: true, read: false]
          end

        assert reads(resource) == Enum.sort(expected)
      end
    end

    for kind <- [:blob, :attachment] do
      test "is the fallback on #{kind} resource, with the pagination of defaults [:read]" do
        fallback = compile(unquote(kind), :fallback_read)
        defaults = compile(unquote(kind), :fallback_defaults_read, actions: "defaults [:read]")

        assert %{name: :read, pagination: %{} = pagination} =
                 Ash.Resource.Info.primary_action(fallback, :read)

        assert pagination == Ash.Resource.Info.primary_action(defaults, :read).pagination
      end
    end

    test "on the fallback, Ash.read!/1 returns a list and page: a page" do
      blob = compile(:blob, :paged)
      attachment = compile(:attachment, :paged)

      for key <- ["a", "b"] do
        Ash.Seed.seed!(blob, %{key: key, filename: "f", service_name: AshStorage.Service.Test})
        Ash.Seed.seed!(attachment, %{name: key, blob_id: Ash.UUID.generate()})
      end

      for resource <- [blob, attachment] do
        assert [_, _] = Ash.read!(resource)
        assert %{results: [_]} = Ash.read!(resource, page: [limit: 1])
      end
    end

    test "a read named :read that is not primary does not compile" do
      error =
        compile_error(:blob, :not_primary_read, actions: "read :read\n read :mine do\n end")

      assert error.path == [:actions, :read]

      assert error.message =~
               "declares a read action named `:read` that is not primary, and no primary read action"

      assert error.message =~ "Mark the action `primary? true`, or give it another name."
    end
  end

  describe "a generated action name" do
    test "declared on a blob resource, as an action of another type, does not compile" do
      error = compile_error(:blob, :named_purge, actions: "update :purge_blob")

      assert error.path == [:actions, :purge_blob]

      assert error.message ==
               "AshStorage.InternalActionsTest.NamedPurgeBlob declares the action " <>
                 "`:purge_blob`. AshStorage generates an action of that name on a blob " <>
                 "resource. Rename yours; resource-level changes, validations, preparations " <>
                 "and policies apply to the generated action too.\n"
    end

    test "declared on an attachment resource does not compile" do
      error = compile_error(:attachment, :named_read, actions: "read :read_attachments")

      assert error.path == [:actions, :read_attachments]

      assert error.message =~
               "declares the action `:read_attachments`. AshStorage generates an action of " <>
                 "that name on an attachment resource. Rename yours;"
    end

    test "of the other resource is free" do
      resource = compile(:attachment, :blob_named, actions: "read :read_blobs")
      assert Ash.Resource.Info.action(resource, :read_blobs)
    end
  end

  describe "the generated actions" do
    test "are these, of these types, and none is primary" do
      blob = compile(:blob, :listed)
      attachment = compile(:attachment, :listed)

      generated = fn resource ->
        resource
        |> Ash.Resource.Info.actions()
        |> Enum.reject(&(&1.name == :read))
        |> Enum.map(&{&1.name, &1.type, &1.primary?})
        |> Enum.sort()
      end

      assert generated.(blob) == [
               {:complete_analysis, :update, false},
               {:create_blob, :create, false},
               {:create_variant, :create, false},
               {:destroy_blob, :destroy, false},
               {:generate_variant, :update, false},
               {:mark_for_purge, :update, false},
               {:purge_blob, :destroy, false},
               {:read_blobs, :read, false},
               {:run_pending_analyzers, :update, false},
               {:sweep_blob, :update, false},
               {:update_blob, :update, false}
             ]

      assert generated.(attachment) == [
               {:create_attachment, :create, false},
               {:destroy_attachment, :destroy, false},
               {:read_attachments, :read, false}
             ]
    end
  end

  describe "names reserved on a host" do
    for {kind, section, declaration, name} <- [
          {"action", :actions, "actions do\n update :attach_cover\n end", :attach_cover},
          {"action", :actions, "actions do\n update :purge_cover\n end", :purge_cover},
          {"relationship", :relationships,
           "relationships do\n has_one :cover, AshStorage.Test.Blob\n end", :cover},
          {"attribute", :attributes, "attributes do\n attribute :cover_url, :string\n end",
           :cover_url},
          {"calculation", :calculations,
           "calculations do\n calculate :cover_thumb_url, :string, expr(\"x\")\n end",
           :cover_thumb_url}
        ] do
      test "the #{kind} #{name} does not compile" do
        error = compile_host_error(:"clashing_#{unquote(name)}", unquote(declaration))

        assert error.path == [unquote(section), unquote(name)]

        assert error.message =~
                 "declares the #{unquote(kind)} `#{inspect(unquote(name))}`, which AshStorage " <>
                   "generates for the attachment `:cover`. Rename the #{unquote(kind)} or the " <>
                   "attachment."
      end
    end
  end

  describe "an AshOban trigger on a generated action" do
    for {case_name, read_action, expected} <- [
          {"no read_action", "", :read},
          {"read_action :read", "read_action :read", :read},
          {"read_action :read_blobs", "read_action :read_blobs", :read_blobs}
        ] do
      test "with #{case_name} compiles and reads through #{inspect(expected)}" do
        name = unquote(case_name) |> String.replace(~r/\W+/, "_")
        module = Module.concat(__MODULE__, Macro.camelize("trigger_#{name}_blob"))
        compile_string(trigger_blob(module, unquote(read_action)))

        assert [%{name: :purge, read_action: unquote(expected)}] =
                 AshOban.Info.oban_triggers(module)
      end
    end

    test "with a read action that does not exist does not compile" do
      error = compile_trigger_error(:trigger_nope, "read_action :nope")

      assert error.path == [:oban, :triggers, :purge]

      assert error.message ==
               "The AshOban trigger `:purge` on AshStorage.InternalActionsTest.TriggerNopeBlob " <>
                 "runs `:purge_blob` and reads through `:nope`, which is not a read action of " <>
                 "the resource.\n"
    end

    test "without read_action, over a primary read without keyset pagination, is AshOban's error" do
      error =
        compile_trigger_error(:trigger_unpaged, "", "read :mine do\n primary? true\n end")

      assert error.path == [:oban, :triggers, :purge, :read_action]
    end

    # A host that asks for a job its blob resource has no trigger for does not
    # compile, and the error shows the trigger to add
    test "a host with an :oban analyzer over a blob resource without AshOban does not compile" do
      error =
        oban_host_error(
          :analyzer_post,
          AshStorage.Test.Blob,
          "has_one_attached :cover do\n analyzer AshStorage.Test.TestAnalyzer, analyze: :oban\n end"
        )

      assert error.path == [:storage, :has_one_attached, :cover]

      assert error.message == """
             AshStorage.InternalActionsTest.AnalyzerPost's attachment :cover runs the analyzer AshStorage.Test.TestAnalyzer with `analyze: :oban`, which needs a background job, but its blob resource AshStorage.Test.Blob has no AshOban trigger named `:run_pending_analyzers`. Add `AshOban` to the extensions of AshStorage.Test.Blob, and a trigger:

                 oban do
                   triggers do
                     trigger :run_pending_analyzers do
                       action :run_pending_analyzers
                       read_action :read_blobs
                       where expr(pending_analyzers == true)
                       scheduler_module_name AshStorage.Test.Blob.RunPendingAnalyzersScheduler
                       worker_module_name AshStorage.Test.Blob.RunPendingAnalyzersWorker
                     end
                   end
                 end
             """
    end

    test "a host with an :oban variant over a blob resource without that trigger does not compile" do
      blob = Module.concat(__MODULE__, PurgeOnlyBlob)
      compile_string(trigger_blob(blob, "read_action :read_blobs"))

      error =
        oban_host_error(
          :variant_post,
          blob,
          "has_many_attached :docs do\n variant :upper, AshStorage.Test.UppercaseVariant, generate: :oban\n end"
        )

      assert error.path == [:storage, :has_many_attached, :docs]

      assert error.message =~
               "AshStorage.InternalActionsTest.VariantPost's attachment :docs runs the variant " <>
                 ":upper with `generate: :oban`, which needs a background job, but its blob " <>
                 "resource #{inspect(blob)} has no AshOban trigger named " <>
                 "`:generate_variant`. Add one to #{inspect(blob)}:"

      assert error.message =~ "trigger :generate_variant do"
      assert error.message =~ "where expr(variant_due)"
    end

    test "a host with an :oban analyzer whose trigger has another name does not compile" do
      blob = Module.concat(__MODULE__, AnalyzeElsewhereBlob)

      compile_string(
        trigger_blob(blob, "read_action :read_blobs", "", {:analyze, :run_pending_analyzers})
      )

      error =
        oban_host_error(
          :renamed_post,
          blob,
          "has_one_attached :cover do\n analyzer AshStorage.Test.TestAnalyzer, analyze: :oban\n end"
        )

      assert error.path == [:storage, :has_one_attached, :cover]

      assert error.message =~
               "resource #{inspect(blob)} has no AshOban trigger named " <>
                 "`:run_pending_analyzers`. Its trigger `:analyze` runs that action, but " <>
                 "AshStorage enqueues the job on the trigger named `:run_pending_analyzers`. " <>
                 "Rename it:"

      assert error.message =~ "trigger :run_pending_analyzers do"
    end

    test "a trigger on a generated action under another name is not the library's" do
      module = Module.concat(__MODULE__, TriggerElsewhere)
      compile_string(trigger_blob(module, "read_action :read_blobs"))

      assert AshStorage.Pipeline.Triggers.declared?(module, :purge_blob) == false
    end
  end

  describe "an AshOban trigger named after a generated action" do
    for name <- [:generate_variant, :purge_blob, :run_pending_analyzers, :sweep_blob] do
      test "#{inspect(name)}, on another action, does not compile" do
        name = unquote(name)
        module = Module.concat(__MODULE__, Macro.camelize("misnamed_#{name}_blob"))

        error =
          assert_raise Spark.Error.DslError, fn ->
            compile_string(
              trigger_blob(module, "read_action :read_blobs", "update :touch", {name, :touch})
            )
          end

        assert error.path == [:oban, :triggers, name]

        assert error.message ==
                 "The AshOban trigger `#{inspect(name)}` on #{inspect(module)} runs `:touch`. " <>
                   "AshStorage enqueues its jobs on the triggers named `:generate_variant`, " <>
                   "`:purge_blob`, `:run_pending_analyzers` and `:sweep_blob`, and " <>
                   "each must run " <>
                   "the action of its name. Set `action #{inspect(name)}` on this trigger, or " <>
                   "give the trigger another name.\n"
      end
    end

    test ":purge_blob without a where does not compile" do
      module = Module.concat(__MODULE__, UnboundPurgeBlob)

      error =
        assert_raise Spark.Error.DslError, fn ->
          compile_string(
            trigger_blob(module, "read_action :read_blobs", "", {:purge_blob, :purge_blob, ""})
          )
        end

      assert error.path == [:oban, :triggers, :purge_blob]

      assert error.message == """
             The AshOban trigger `:purge_blob` on #{inspect(module)} has no `where`. The `:purge_blob` action purges any blob it is given that no attachment row references, so without a `where` the trigger's scheduler would purge every unattached blob, not only those awaiting a purge. Add this line to the trigger:

                 where expr(state == :purging)
             """
    end

    test ":sweep_blob without a where does not compile" do
      module = Module.concat(__MODULE__, UnboundSweepTrigger)

      error =
        assert_raise Spark.Error.DslError, fn ->
          compile_string(
            trigger_blob(module, "read_action :read_blobs", "", {:sweep_blob, :sweep_blob, ""})
          )
        end

      assert error.path == [:oban, :triggers, :sweep_blob]

      assert error.message == """
             The AshOban trigger `:sweep_blob` on #{inspect(module)} has no `where`. The `:sweep_blob` action checks each blob it is given again, but without a `where` the trigger's scheduler would enqueue a job for every blob, not only those the sweep purges. Add this line to the trigger:

                 where expr(sweepable)
             """
    end

    test ":generate_variant without a where does not compile" do
      module = Module.concat(__MODULE__, UnboundGenerateVariant)

      error =
        assert_raise Spark.Error.DslError, fn ->
          compile_string(
            trigger_blob(
              module,
              "read_action :read_blobs",
              "",
              {:generate_variant, :generate_variant, ""}
            )
          )
        end

      assert error.path == [:oban, :triggers, :generate_variant]

      assert error.message == """
             The AshOban trigger `:generate_variant` on #{inspect(module)} has no `where`. The `:generate_variant` action leaves a blob alone that is no variant due, but without a `where` the trigger's scheduler would enqueue a job for every blob, not only the variant rows no call is generating. Add this line to the trigger:

                 where expr(variant_due)
             """
    end

    for {name, action} <- [
          run_pending_variants: :run_pending_variants,
          variants: :run_pending_variants
        ] do
      test "#{inspect(name)} on #{inspect(action)} does not compile, and names the replacement" do
        {name, action} = {unquote(name), unquote(action)}
        module = Module.concat(__MODULE__, Macro.camelize("old_#{name}_blob"))

        error =
          assert_raise Spark.Error.DslError, fn ->
            compile_string(
              trigger_blob(module, "read_action :read_blobs", "", {name, action, ""})
            )
          end

        assert error.path == [:oban, :triggers, name]

        assert error.message =~
                 "The AshOban trigger `#{inspect(name)}` on #{inspect(module)} names " <>
                   "`:run_pending_variants`, which AshStorage no longer has. Variants are " <>
                   "generated one job per variant row, on a trigger named `:generate_variant`."

        assert error.message =~ "trigger :generate_variant do"
        assert error.message =~ "where expr(variant_due)"
      end
    end

    test "under another name, on :purge_blob without a where, compiles" do
      module = Module.concat(__MODULE__, UnboundSweepBlob)

      compile_string(
        trigger_blob(module, "read_action :read_blobs", "", {:sweep, :purge_blob, ""})
      )

      assert %{name: :sweep, where: nil} = AshOban.Info.oban_trigger(module, :sweep)
    end

    test "on the action of its name compiles and is the library's" do
      module = Module.concat(__MODULE__, TriggerNamed)

      compile_string(
        trigger_blob(module, "read_action :read_blobs", "", {:purge_blob, :purge_blob})
      )

      assert AshStorage.Pipeline.Triggers.declared?(module, :purge_blob)
    end
  end

  describe "on resources that declare no read" do
    defmodule Storage do
      @moduledoc false
      use AshStorage.Test.StorageResources,
        hosts: [{"counted_post", AshStorage.InternalActionsTest.CountedPost}]
    end

    defmodule CountedPost do
      @moduledoc false
      use Ash.Resource,
        domain: AshStorage.Test.OpenDomain,
        data_layer: Ash.DataLayer.Ets,
        extensions: [AshStorage]

      ets do
        private? true
      end

      storage do
        service({AshStorage.Service.Test, []})
        blob_resource(AshStorage.InternalActionsTest.Storage.Blob)
        attachment_resource(AshStorage.InternalActionsTest.Storage.Attachment)

        has_many_attached(:docs)
      end

      attributes do
        uuid_primary_key :id
      end

      aggregates do
        count :docs_count, :docs
      end

      actions do
        defaults [:read, create: []]
      end
    end

    test "an aggregate over an attachment relationship works" do
      post = Ash.create!(CountedPost, %{})
      {:ok, _} = Operations.attach(post, :docs, "a", filename: "a.txt")
      {:ok, _} = Operations.attach(post, :docs, "b", filename: "b.txt")

      assert Ash.load!(post, :docs_count).docs_count == 2
    end

    test "Ash.load/3 on an attachment record works" do
      post = Ash.create!(CountedPost, %{})
      {:ok, %{attachment: attachment}} = Operations.attach(post, :docs, "a", filename: "a.txt")

      assert Ash.load!(attachment, [:url, :blob]).blob.filename == "a.txt"
      assert Ash.get!(Storage.Attachment, attachment.id).id == attachment.id
    end
  end

  # Compiles a host over `blob` with `attachment` in its storage section, and
  # returns the error its compile raises
  defp oban_host_error(name, blob, attachment) do
    module = Module.concat(__MODULE__, Macro.camelize("#{name}"))

    assert_raise Spark.Error.DslError, fn ->
      compile_string("""
      defmodule #{inspect(module)} do
        use Ash.Resource,
          domain: AshStorage.Test.OpenDomain,
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshStorage]

        storage do
          service({AshStorage.Service.Test, []})
          blob_resource(#{inspect(blob)})
          attachment_resource(AshStorage.InternalActionsTest.Storage.Attachment)

          #{attachment}
        end

        attributes do
          uuid_primary_key :id
        end
      end
      """)
    end
  end

  # Compiles a blob or attachment resource with `actions` in its actions
  # section, and returns it
  defp compile(kind, name, opts \\ []) do
    module = Module.concat(__MODULE__, Macro.camelize("#{name}_#{kind}"))
    compile_string(resource(kind, module, opts[:actions] || ""))
    module
  end

  defp compile_error(kind, name, opts) do
    module = Module.concat(__MODULE__, Macro.camelize("#{name}_#{kind}"))

    assert_raise Spark.Error.DslError, fn ->
      compile_string(resource(kind, module, opts[:actions] || ""))
    end
  end

  defp resource(kind, module, actions) do
    {extension, section} =
      case kind do
        :blob ->
          {"AshStorage.BlobResource", "blob do\n end"}

        :attachment ->
          {"AshStorage.AttachmentResource",
           "attachment do\n blob_resource AshStorage.Test.Blob\n end"}
      end

    """
    defmodule #{inspect(module)} do
      use Ash.Resource,
        domain: AshStorage.Test.OpenDomain,
        data_layer: Ash.DataLayer.Ets,
        extensions: [#{extension}]

      ets do
        private? true
      end

      #{section}

      attributes do
        uuid_primary_key :id
      end

      actions do
        #{actions}
      end
    end
    """
  end

  defp compile_host_error(name, declaration) do
    module = Module.concat(__MODULE__, Macro.camelize("#{name}"))

    assert_raise Spark.Error.DslError, fn ->
      compile_string("""
      defmodule #{inspect(module)} do
        use Ash.Resource,
          domain: AshStorage.Test.OpenDomain,
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshStorage]

        storage do
          service({AshStorage.Service.Test, []})
          blob_resource(AshStorage.Test.Blob)
          attachment_resource(AshStorage.Test.Attachment)

          has_one_attached :cover do
            variant :thumb, AshStorage.Test.UppercaseVariant
          end
        end

        #{declaration}
      end
      """)
    end
  end

  defp compile_trigger_error(name, read_action, actions \\ "") do
    module = Module.concat(__MODULE__, Macro.camelize("#{name}_blob"))

    assert_raise Spark.Error.DslError, fn ->
      compile_string(trigger_blob(module, read_action, actions))
    end
  end

  defp trigger_blob(module, read_action, actions \\ "", trigger \\ {:purge, :purge_blob}) do
    {name, action, where} =
      case trigger do
        {name, action} -> {name, action, "where expr(state == :purging)"}
        {name, action, where} -> {name, action, where}
      end

    """
    defmodule #{inspect(module)} do
      use Ash.Resource,
        domain: AshStorage.Test.OpenDomain,
        data_layer: Ash.DataLayer.Ets,
        extensions: [AshStorage.BlobResource, AshOban]

      ets do
        private? true
      end

      blob do
      end

      oban do
        triggers do
          trigger #{inspect(name)} do
            action #{inspect(action)}
            #{read_action}
            #{where}
            scheduler_module_name #{inspect(module)}.Scheduler
            worker_module_name #{inspect(module)}.Worker
          end
        end
      end

      attributes do
        uuid_primary_key :id
      end

      actions do
        #{actions}
      end
    end
    """
  end

  # Spark prints a verifier's error as a warning; none is expected here, so the
  # output is captured only to keep a failing compile's noise out of the run
  defp compile_string(code) do
    ExUnit.CaptureIO.capture_io(:stderr, fn -> Code.compile_string(code) end)
  end
end
