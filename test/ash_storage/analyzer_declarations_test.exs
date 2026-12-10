defmodule AshStorage.AnalyzerDeclarationsTest do
  # Which host's declaration an analyzer runs with: the one of the host whose
  # attachment row holds the blob. Two hosts on one attachment resource each
  # declare an attachment of the same name, with the same analyzer and other
  # options; the blob is attached to the second only. For a polymorphic
  # attachment resource the row's `record_type` tells the hosts apart, for
  # one with two `belongs_to_resource` entries the foreign key that is set,
  # and a host that an attachment resource lists but does not use has no
  # rows there, whatever the table holds.
  use AshStorage.StorageCase, async: false

  import ExUnit.CaptureLog

  alias AshStorage.Operations

  defmodule OptsAnalyzer do
    @moduledoc false
    # Returns the options it was called with
    @behaviour AshStorage.Analyzer

    @impl true
    def accept?(_content_type), do: true

    @impl true
    def analyze(_path, opts), do: {:ok, %{"opts" => inspect(opts)}}
  end

  defmodule Shared do
    @moduledoc false
    use AshStorage.Test.StorageResources, attachment: false
  end

  # Polymorphic. `ElsewherePost` is listed first but keeps its files in
  # `Elsewhere.Attachment`.
  defmodule Poly do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.AnalyzerDeclarationsTest.Shared.Blob,
      hosts: [
        {"elsewhere_post", AshStorage.AnalyzerDeclarationsTest.ElsewherePost},
        {"first_poly", AshStorage.AnalyzerDeclarationsTest.FirstPoly},
        {"second_poly", AshStorage.AnalyzerDeclarationsTest.SecondPoly}
      ]
  end

  defmodule Elsewhere do
    @moduledoc false
    use AshStorage.Test.StorageResources,
      blob: AshStorage.AnalyzerDeclarationsTest.Shared.Blob,
      host: AshStorage.AnalyzerDeclarationsTest.ElsewherePost
  end

  defmodule TwoParents do
    @moduledoc false
    use Ash.Resource,
      domain: AshStorage.Test.OpenDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshStorage.AttachmentResource]

    ets do
      private? true
    end

    attachment do
      blob_resource(AshStorage.AnalyzerDeclarationsTest.Shared.Blob)
      belongs_to_resource(:first_post, AshStorage.AnalyzerDeclarationsTest.FirstPost)
      belongs_to_resource(:second_post, AshStorage.AnalyzerDeclarationsTest.SecondPost)
    end

    attributes do
      uuid_primary_key :id
    end
  end

  for {name, attachment, mode} <- [
        {FirstPoly, AshStorage.AnalyzerDeclarationsTest.Poly.Attachment, :first},
        {SecondPoly, AshStorage.AnalyzerDeclarationsTest.Poly.Attachment, :second},
        {FirstPost, AshStorage.AnalyzerDeclarationsTest.TwoParents, :first},
        {SecondPost, AshStorage.AnalyzerDeclarationsTest.TwoParents, :second},
        {ElsewherePost, AshStorage.AnalyzerDeclarationsTest.Elsewhere.Attachment, :elsewhere}
      ] do
    defmodule Module.concat(__MODULE__, name) do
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
        blob_resource(AshStorage.AnalyzerDeclarationsTest.Shared.Blob)
        attachment_resource(attachment)

        has_one_attached :doc do
          analyzer({AshStorage.AnalyzerDeclarationsTest.OptsAnalyzer, mode: mode})
        end
      end

      attributes do
        uuid_primary_key :id
      end

      actions do
        defaults [:read, :destroy, create: []]
      end
    end
  end

  alias __MODULE__.{ElsewherePost, SecondPoly, SecondPost}

  defp attach!(host) do
    record = Ash.create!(host, %{})

    {:ok, %{blob: blob}} =
      Operations.attach(record, :doc, "data", filename: "a.txt", content_type: "text/plain")

    blob
  end

  # Runs the analyzer again, as the job would, with the declaration the
  # blob's rows lead to
  defp rerun(blob) do
    log =
      capture_log(fn ->
        {:ok, blob} = Operations.run_analyzer(blob, :opts_analyzer)
        send(self(), {:rerun, blob})
      end)

    assert_received {:rerun, blob}
    {blob.analysis["opts_analyzer"]["opts"], log}
  end

  test "a polymorphic row runs the declaration of the host its record_type names" do
    blob = attach!(SecondPoly)

    {opts, log} = rerun(blob)

    assert opts == inspect(mode: :second)
    refute log =~ "declared differently"
  end

  test "a row with two belongs_to_resource entries runs the declaration of the one that is set" do
    blob = attach!(SecondPost)

    {opts, log} = rerun(blob)

    assert opts == inspect(mode: :second)
    refute log =~ "declared differently"
  end

  test "a row of a host that keeps its files in another attachment resource does not count" do
    blob = attach!(SecondPoly)

    # a row for the first host the polymorphic resource lists, which keeps
    # its own files elsewhere, as an earlier configuration could have left it
    elsewhere = Ash.create!(ElsewherePost, %{})

    Ash.Seed.seed!(Poly.Attachment, %{
      name: "doc",
      record_type: "elsewhere_post",
      record_id: elsewhere.id,
      blob_id: blob.id
    })

    {opts, log} = rerun(blob)

    assert opts == inspect(mode: :second)
    refute log =~ "declared differently"
  end
end
