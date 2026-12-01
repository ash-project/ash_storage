defmodule AshStorage.AnalyzerWriteBackTest do
  # A background analyzer's `write_attributes`, written to the host record by
  # `AshStorage.Operations.run_analyzer/3`, which is what its job calls.
  use AshStorage.StorageCase, async: false

  import AshStorage.Test.Helpers, only: [pending_analyzers: 1, put_analyzers!: 2]

  import ExUnit.CaptureLog

  alias AshStorage.Operations

  @analyzer to_string(AshStorage.Test.TestAnalyzer)

  defmodule SetByUpdate do
    @moduledoc false
    use Ash.Resource.Change

    @impl true
    def change(changeset, _opts, _context),
      do: Ash.Changeset.force_change_attribute(changeset, :by_update, true)
  end

  defmodule SetByGlobal do
    @moduledoc false
    use Ash.Resource.Change

    @impl true
    def change(changeset, _opts, _context),
      do: Ash.Changeset.force_change_attribute(changeset, :by_global, true)
  end

  defmodule Explode do
    @moduledoc false
    use Ash.Resource.Change

    @impl true
    def change(_changeset, _opts, _context), do: raise("the host's change failed")
  end

  # A polymorphic attachment resource for the hosts of this file
  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [
        {"raising_host", AshStorage.AnalyzerWriteBackTest.RaisingHost},
        {"host", AshStorage.AnalyzerWriteBackTest.Host},
        {"edit_only_host", AshStorage.AnalyzerWriteBackTest.EditOnlyHost},
        {"tenant_host", AshStorage.AnalyzerWriteBackTest.TenantHost},
        {"no_writes_host", AshStorage.AnalyzerWriteBackTest.NoWritesHost},
        {"colliding_host", AshStorage.AnalyzerWriteBackTest.CollidingHost}
      ]
  end

  # A host whose every update raises
  defmodule RaisingHost do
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
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.AnalyzerWriteBackTest.Storage.Attachment)

      has_one_attached :doc do
        analyzer(AshStorage.Test.TestAnalyzer, write_attributes: [line_count: :lines])
      end
    end

    changes do
      change AshStorage.AnalyzerWriteBackTest.Explode, on: [:update]
    end

    attributes do
      uuid_primary_key :id
      attribute :lines, :integer, public?: true
    end

    actions do
      defaults [:read, create: []]
    end
  end

  # A host with an `:update` action that does more than write, a change and a
  # validation for every update, and a non-public attribute for the result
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
      service({AshStorage.Service.Test, []})
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.AnalyzerWriteBackTest.Storage.Attachment)

      has_one_attached :doc do
        analyzer(AshStorage.Test.TestAnalyzer, write_attributes: [line_count: :lines])
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :lines, :integer
      attribute :by_update, :boolean, default: false, public?: true
      attribute :by_global, :boolean, default: false, public?: true
    end

    changes do
      change AshStorage.AnalyzerWriteBackTest.SetByGlobal, on: [:update]
    end

    validations do
      validate compare(:lines, less_than: 10), on: [:update], where: [present(:lines)]
    end

    actions do
      defaults [:read, :destroy, create: []]

      update :update do
        primary? true
        require_atomic? false
        change AshStorage.AnalyzerWriteBackTest.SetByUpdate
      end
    end
  end

  # A host whose only update action has another name
  defmodule EditOnlyHost do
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
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.AnalyzerWriteBackTest.Storage.Attachment)

      has_one_attached :doc do
        analyzer(AshStorage.Test.TestAnalyzer, write_attributes: [line_count: :lines])
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :lines, :integer, public?: true
    end

    actions do
      defaults [:read, create: []]
      update :edit
    end
  end

  # A host inside a tenant, over a blob resource without one
  defmodule TenantHost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    multitenancy do
      strategy :attribute
      attribute :org_id
    end

    storage do
      service({AshStorage.Service.Test, []})
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.AnalyzerWriteBackTest.Storage.Attachment)

      has_one_attached :doc do
        analyzer(AshStorage.Test.TestAnalyzer, write_attributes: [line_count: :lines])
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :org_id, :string, allow_nil?: false, public?: true
      attribute :lines, :integer, public?: true
    end

    actions do
      defaults [:read, create: []]
    end
  end

  # A host whose analyzers write nothing, so it has no write action
  defmodule NoWritesHost do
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
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.AnalyzerWriteBackTest.Storage.Attachment)

      has_one_attached :doc do
        analyzer(AshStorage.Test.TestAnalyzer)
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :lines, :integer, public?: true
    end

    actions do
      defaults [:read, create: []]
    end
  end

  # A blob with a pending entry for `TestAnalyzer` that writes to `record`, as
  # an attach with an `analyze: :oban` analyzer leaves it
  defp pending_blob!(
         record,
         content,
         write_target \\ %{},
         write_attributes \\ %{"line_count" => "lines"}
       ) do
    {:ok, blob, :stored} =
      AshStorage.Pipeline.store(
        AshStorage.Pipeline.Source.new(content, content_type: "text/plain"),
        elem(AshStorage.Pipeline.resolve(record.__struct__, :doc), 1),
        %AshStorage.Pipeline.Scope{},
        nil
      )

    put_analyzers!(
      blob,
      pending_analyzers([
        {AshStorage.Test.TestAnalyzer,
         %{
           "write_attributes" => write_attributes,
           "write_target" =>
             Map.merge(
               %{"resource" => to_string(record.__struct__), "id" => record.id},
               write_target
             )
         }}
      ])
    )
  end

  defp lines(content), do: Enum.map_join(1..content, "\n", &"line #{&1}")

  test "a host without an :update action gets the result" do
    post = Ash.create!(EditOnlyHost, %{})
    blob = pending_blob!(post, lines(3))

    assert {:ok, _} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)
    assert Ash.get!(EditOnlyHost, post.id).lines == 3
  end

  # `lines` is not public, so only a forced write reaches it
  test "the host's :update action does not run, the changes for every update do" do
    post = Ash.create!(Host, %{})
    blob = pending_blob!(post, lines(3))

    assert {:ok, blob} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)

    post = Ash.get!(Host, post.id)
    assert post.lines == 3
    refute post.by_update
    assert post.by_global
    refute Map.has_key?(blob.analyzers[@analyzer], "write_error")
  end

  test "a missing host record is logged and skipped" do
    post = Ash.create!(Host, %{})
    blob = pending_blob!(post, lines(3), %{"id" => Ash.UUID.generate()})

    log =
      capture_log(fn ->
        assert {:ok, blob} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)
        send(self(), {:blob, blob})
      end)

    assert_received {:blob, blob}
    assert blob.analyzers[@analyzer]["status"] == "complete"
    refute Map.has_key?(blob.analyzers[@analyzer], "write_error")
    assert log =~ "not found or not readable"
    assert log =~ blob.id
  end

  test "a write that fails is recorded on the entry and logged" do
    post = Ash.create!(Host, %{})
    blob = pending_blob!(post, lines(12))

    log =
      capture_log(fn ->
        assert {:ok, blob} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)
        send(self(), {:blob, blob})
      end)

    assert_received {:blob, blob}
    entry = blob.analyzers[@analyzer]
    assert entry["status"] == "complete"
    assert entry["write_error"] =~ "less than"
    assert blob.metadata["line_count"] == 12
    assert log =~ "AshStorage.Test.TestAnalyzer"
    assert is_nil(Ash.get!(Host, post.id).lines)
  end

  test "a later write that succeeds removes the recorded error" do
    post = Ash.create!(Host, %{})
    blob = pending_blob!(post, lines(12))
    capture_log(fn -> {:ok, _} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer) end)

    blob = pending_blob!(post, lines(4))

    assert {:ok, blob} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)
    refute Map.has_key?(blob.analyzers[@analyzer], "write_error")
    assert Ash.get!(Host, post.id).lines == 4
  end

  test "the host is read and written in the tenant its write target records" do
    post = Ash.create!(TenantHost, %{}, tenant: "org-1")
    blob = pending_blob!(post, lines(2), %{"tenant" => "org-1"})

    assert {:ok, blob} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)
    refute Map.has_key?(blob.analyzers[@analyzer], "write_error")
    assert Ash.get!(TenantHost, post.id, tenant: "org-1").lines == 2
  end

  test "the write action sets the attributes the analyzers name" do
    post = Ash.create!(Host, %{})
    key = AshStorage.Changes.WriteAnalyzerAttributes.context_key()

    post =
      post
      |> Ash.Changeset.new()
      |> Ash.Changeset.set_context(%{private: %{key => %{"lines" => 2}}})
      |> Ash.Changeset.for_update(:write_analyzer_attributes, %{})
      |> Ash.update!()

    assert post.lines == 2
  end

  # An entry left from an earlier `write_attributes` declaration
  for {shape, attribute} <- [
        {"an attribute no analyzer declares", "by_update"},
        {"a name that is no attribute", "no_such_attribute"}
      ] do
    test "an entry naming #{shape} records a write error and writes nothing" do
      post = Ash.create!(Host, %{})

      blob =
        pending_blob!(post, lines(2), %{}, %{
          "line_count" => "lines",
          "word_count" => unquote(attribute)
        })

      # the analyzer returns a word count only when asked to
      blob =
        Ash.update!(
          blob,
          %{
            analyzers:
              put_in(blob.analyzers, [@analyzer, "opts"], %{"include_word_count" => true})
          },
          action: :update_metadata
        )

      log =
        capture_log(fn ->
          assert {:ok, blob} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)
          send(self(), {:blob, blob})
        end)

      assert_received {:blob, blob}
      entry = blob.analyzers[@analyzer]
      assert entry["status"] == "complete"
      assert entry["write_error"] =~ inspect(unquote(attribute))
      assert log =~ "could not write"

      post = Ash.get!(Host, post.id)
      assert is_nil(post.lines)
      refute post.by_update
    end
  end

  test "an entry whose host has no write action records a write error" do
    post = Ash.create!(NoWritesHost, %{})
    blob = pending_blob!(post, lines(2))

    capture_log(fn ->
      assert {:ok, blob} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)
      send(self(), {:blob, blob})
    end)

    assert_received {:blob, blob}
    assert blob.analyzers[@analyzer]["write_error"] =~ ":write_analyzer_attributes"
  end

  test "an application action named :write_analyzer_attributes is refused at compile time" do
    assert_raise Spark.Error.DslError, ~r/Multiple actions .* `write_analyzer_attributes`/s, fn ->
      Code.compile_string("""
      defmodule AshStorage.AnalyzerWriteBackTest.CollidingHost do
        use Ash.Resource,
          domain: AshStorage.Test.OpenDomain,
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshStorage]

        storage do
          service({AshStorage.Service.Test, []})
          blob_resource(AshStorage.Test.Blob)
          attachment_resource(AshStorage.AnalyzerWriteBackTest.Storage.Attachment)

          has_one_attached :doc do
            analyzer(AshStorage.Test.TestAnalyzer, write_attributes: [line_count: :lines])
          end
        end

        attributes do
          uuid_primary_key :id
          attribute :lines, :integer, public?: true
        end

        actions do
          defaults [:read]
          update :write_analyzer_attributes, accept: [:lines]
        end
      end
      """)
    end
  end

  # A renamed or removed host module, or an entry written by hand
  for {shape, name} <- [
        {"a name that is no atom", "Elixir.AshStorage.AnalyzerWriteBackTest.NeverDefinedHost"},
        {"an atom that is no module", to_string(:"Elixir.AshStorage.AnalyzerWriteBackTest.Gone")},
        {"a module that is no resource", "Elixir.String"}
      ] do
    test "a write target naming #{shape} is recorded, and the analysis completes" do
      post = Ash.create!(Host, %{})
      blob = pending_blob!(post, lines(2), %{"resource" => unquote(name)})

      log =
        capture_log(fn ->
          assert {:ok, blob} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)
          send(self(), {:blob, blob})
        end)

      assert_received {:blob, blob}
      entry = blob.analyzers[@analyzer]
      assert entry["status"] == "complete"
      assert entry["write_error"] == unquote(name) <> " is not an Ash resource"
      refute blob.pending_analyzers
      assert log =~ unquote(name)
    end
  end

  test "a write that raises is recorded, and the analysis completes" do
    post = Ash.create!(RaisingHost, %{})
    blob = pending_blob!(post, lines(2))

    log =
      capture_log(fn ->
        assert {:ok, blob} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)
        send(self(), {:blob, blob})
      end)

    assert_received {:blob, blob}
    assert blob.analyzers[@analyzer]["status"] == "complete"
    assert blob.analyzers[@analyzer]["write_error"] =~ "the host's change failed"
    refute blob.pending_analyzers
    assert log =~ "could not write"
  end

  test "the recorded error has the messages, not the stack traces" do
    post = Ash.create!(Host, %{})

    for {target, expected} <- [
          {%{"id" => "not-a-uuid"}, "invalid primary key"},
          {%{}, "less than"}
        ] do
      blob = pending_blob!(post, lines(12), target)

      capture_log(fn ->
        {:ok, blob} = Operations.run_analyzer(blob, AshStorage.Test.TestAnalyzer)
        send(self(), {:blob, blob})
      end)

      assert_received {:blob, blob}
      write_error = blob.analyzers[@analyzer]["write_error"]
      assert write_error =~ expected
      refute write_error =~ ~r/\.exs?:\d+/
    end
  end

  test "the write action is not public" do
    refute Ash.Resource.Info.action(Host, :write_analyzer_attributes).public?
  end
end
