defmodule AshStorage.AttributeVisibilityTest do
  # Which generated attributes of blob and attachment resources a reader sees
  # and an action of the user's may change, and how the library writes the
  # rest.
  use AshStorage.StorageCase, async: false

  alias AshStorage.Pipeline.Rows
  alias AshStorage.Test.{Attachment, Blob, MultiAttachment, PolymorphicAttachment}

  # `{public?, writable?}` per generated attribute
  defp visibility(resource, names) do
    Map.new(names, fn name ->
      attribute = Ash.Resource.Info.attribute(resource, name)
      {name, {attribute.public?, attribute.writable?}}
    end)
  end

  describe "the blob resource's attributes" do
    test "only filename and metadata are public and writable" do
      assert visibility(Blob, [:filename, :metadata]) == %{
               filename: {true, true},
               metadata: {true, true}
             }
    end

    test "content_type, byte_size and analysis are public, not writable" do
      assert visibility(Blob, [:content_type, :byte_size, :analysis]) == %{
               content_type: {true, false},
               byte_size: {true, false},
               analysis: {true, false}
             }
    end

    test "the rest is private and not writable" do
      names = [
        :key,
        :checksum,
        :service_name,
        :service_opts,
        :ash_storage,
        :state,
        :inserted_at,
        :updated_at,
        :pending_analyzers,
        :variant_of_blob_id,
        :variant_name,
        :variant_digest,
        :variant_status
      ]

      assert visibility(Blob, names) == Map.new(names, &{&1, {false, false}})

      assert Ash.Resource.Info.attribute(Blob, :state).constraints[:one_of] ==
               [:pending, :stored, :purging]

      assert Ash.Resource.Info.attribute(Blob, :variant_status).constraints[:one_of] ==
               [:pending, :processing, :ready, :failed, :not_applicable]
    end

    test "the relationships stay public, but for the one purge reads" do
      for name <- [:source_blob, :variants] do
        assert Ash.Resource.Info.relationship(Blob, name).public?
      end

      refute Ash.Resource.Info.relationship(Blob, :all_variants).public?
    end
  end

  describe "the attachment resource's attributes" do
    test "name is public, not writable" do
      for resource <- [Attachment, MultiAttachment, PolymorphicAttachment] do
        assert visibility(resource, [:name]) == %{name: {true, false}}
      end
    end

    test "the owner and blob keys are private and not writable" do
      for {resource, names} <- [
            {Attachment, [:blob_id, :post_id, :single]},
            {MultiAttachment, [:blob_id, :post_id, :comment_id, :single]},
            {PolymorphicAttachment, [:blob_id, :record_type, :record_id, :single]}
          ] do
        assert visibility(resource, names) == Map.new(names, &{&1, {false, false}})
      end
    end

    test "the relationships stay public" do
      assert Ash.Resource.Info.relationship(Attachment, :blob).public?
      assert Ash.Resource.Info.relationship(Attachment, :post).public?
    end
  end

  test "every generated action accepts nothing" do
    generated = %{
      Blob => AshStorage.BlobResource.Transformers.SetupBlob.generated_actions(),
      Attachment =>
        AshStorage.AttachmentResource.Transformers.SetupAttachment.generated_actions(),
      PolymorphicAttachment =>
        AshStorage.AttachmentResource.Transformers.SetupAttachment.generated_actions()
    }

    checked =
      for {resource, names} <- generated,
          name <- names,
          action <- [Ash.Resource.Info.action(resource, name)],
          action.type in [:create, :update] do
        assert action.accept == [], inspect({resource, name})
        name
      end

    assert :update_blob in checked
    assert :create_attachment in checked
  end

  test "no action takes ash_storage or analysis as input" do
    {:ok, %{blob: blob}} =
      AshStorage.Operations.attach(
        Ash.create!(AshStorage.Test.Post, %{title: "state"}),
        :cover_image,
        "x",
        filename: "x.txt"
      )

    for attribute <- [:ash_storage, :analysis] do
      for action <- [:update_blob, :complete_analysis] do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 Ash.update(blob, %{attribute => %{"v" => 1}}, action: action)

        assert Exception.message(error) =~ to_string(attribute)
      end

      assert {:error, %Ash.Error.Invalid{}} =
               Ash.create(Blob, %{attribute => %{"v" => 1}}, action: :create_blob)
    end
  end

  describe "an action of the user's" do
    test "with `default_accept :*` takes only filename and metadata on a blob" do
      {module, _output} =
        compile(:default_blob, :blob, "default_accept :*\n create :mine\n update :edit")

      for name <- [:mine, :edit] do
        assert Enum.sort(Ash.Resource.Info.action(module, name).accept) == [:filename, :metadata]
      end
    end

    test "with `default_accept :*` takes nothing on an attachment" do
      {module, _output} =
        compile(:default_attachment, :attachment, "default_accept :*\n create :mine")

      assert Ash.Resource.Info.action(module, :mine).accept == []
    end

    # Ash's check runs as a verifier, which Spark prints as a compile warning
    # (it fails a build with `--warnings-as-errors`) from a process that can
    # still be printing when the compile returns, so the tests call the
    # verifier. The action refuses the input either way.
    test "that accepts key is reported when it compiles, and refuses the key" do
      {module, _output} = compile(:accepts_key, :blob, "update :rekey do\n accept [:key]\n end")

      error = accept_error(module)
      assert error.path == [:actions, :rekey, :accept]
      assert error.message =~ "Cannot accept `[:key]` because they are not writable"

      blob =
        Ash.Seed.seed!(module, %{key: "k", filename: "f", service_name: AshStorage.Service.Test})

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Invalid.NoSuchInput{input: :key}]}} =
               Ash.update(blob, %{key: "other"}, action: :rekey)
    end
  end

  # A service whose upload/3 returns attributes a new blob does not take
  defmodule PurgingService do
    @moduledoc false
    use AshStorage.Test.DelegatingService

    @impl true
    def upload(key, data, ctx) do
      :ok = AshStorage.Service.Test.upload(key, data, ctx)

      {:ok,
       %{
         pending_variants: true,
         state: :purging,
         ash_storage: %{"v" => 1},
         metadata: %{"from" => "service"}
       }}
    end
  end

  defmodule Storage do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.Test.Blob,
      hosts: [{"purging_post", AshStorage.AttributeVisibilityTest.PurgingPost}]
  end

  defmodule PurgingPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage]

    ets do
      private? true
    end

    storage do
      service({AshStorage.AttributeVisibilityTest.PurgingService, []})
      blob_resource(AshStorage.Test.Blob)
      attachment_resource(AshStorage.AttributeVisibilityTest.Storage.Attachment)

      has_one_attached(:cover)
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, create: []]
    end
  end

  test "a service's extra attributes may set only what a new blob takes" do
    post = Ash.create!(PurgingPost, %{})

    assert {:error, error} = AshStorage.Operations.attach(post, :cover, "x", filename: "x.txt")

    message = Exception.message(error)

    assert message =~
             "AshStorage.AttributeVisibilityTest.PurgingService returned attributes from " <>
               "upload/3 that a new blob does not take: "

    assert [_, refused] = Regex.run(~r/does not take: (.*?)\. /, message)

    assert refused |> String.split(", ") |> Enum.sort() ==
             [":ash_storage", ":pending_variants", ":state"]

    assert Ash.read!(Blob) == []
  end

  describe "AshStorage.Pipeline.Rows" do
    test "an update of a blob refuses the attributes set when it is created" do
      {:ok, %{blob: blob}} =
        AshStorage.Operations.attach(
          Ash.create!(AshStorage.Test.Post, %{title: "rows"}),
          :cover_image,
          "x",
          filename: "x.txt"
        )

      # the caller's metadata is not the library's to change
      for attrs <- [
            %{service_name: AshStorage.Service.Disk},
            %{key: "elsewhere"},
            %{metadata: %{"a" => 1}}
          ] do
        assert_raise ArgumentError, ~r/is set when it is created and not updated/, fn ->
          Rows.update_blob(blob, :update_blob, attrs, [])
        end
      end

      assert {:ok, %{analysis: %{"a" => 1}}} =
               Rows.update_blob(blob, :update_blob, %{analysis: %{"a" => 1}}, [])
    end
  end

  defp accept_error(module) do
    assert_raise Spark.Error.DslError, fn ->
      Ash.Resource.Verifiers.ValidateAccept.verify(module.spark_dsl_config())
    end
  end

  defp compile(name, kind, actions) do
    module = Module.concat(__MODULE__, Macro.camelize("#{name}"))

    {extension, section} =
      case kind do
        :blob ->
          {"AshStorage.BlobResource", "blob do\n end"}

        :attachment ->
          {"AshStorage.AttachmentResource",
           "attachment do\n blob_resource AshStorage.Test.Blob\n end"}
      end

    output =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        Code.compile_string("""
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
        """)
      end)

    {module, output}
  end
end
