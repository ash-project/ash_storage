defmodule AshStorage.Service.DiskConformanceTest do
  # Its targets are sent through `AshStorage.Plug.DiskUpload`
  use AshStorage.Service.Conformance,
    service: &AshStorage.Test.Helpers.disk_conformance_service/0,
    send: fn target, body ->
      AshStorage.Test.Helpers.send_disk_target(
        AshStorage.Test.Helpers.disk_conformance_service(),
        target,
        body
      )
    end,
    binds: [:byte_size, :checksum]
end

defmodule AshStorage.Service.TestConformanceTest do
  # Its URLs are fetched from the table they name
  use AshStorage.Service.Conformance,
    service:
      {AshStorage.Service.Test, name: :conformance, base_url: "http://test.local/conformance"},
    fetch: &AshStorage.Test.Helpers.fetch_test_url/1,
    send: &AshStorage.Test.Helpers.send_test_target/2,
    binds: [:byte_size, :content_type, :checksum]
end

defmodule AshStorage.Service.MirrorConformanceTest do
  # The Mirror over the default test store and two named ones
  use AshStorage.Service.Conformance,
    service: fn -> AshStorage.Services.fetch!(AshStorage.Test.Blob, :mirrored) end,
    blob_resource: AshStorage.Test.Blob,
    name: :mirrored
end

defmodule AshStorage.Service.StatefulConformanceTest do
  # A service that keeps a state for each file
  use AshStorage.Service.Conformance, service: {AshStorage.Test.StatefulService, []}
end

defmodule AshStorage.Service.StatefulMirrorConformanceTest do
  # A Mirror whose mirror keeps a state for each file
  use AshStorage.Service.Conformance,
    service: fn -> AshStorage.Services.fetch!(AshStorage.Test.Blob, :stateful_mirror) end,
    blob_resource: AshStorage.Test.Blob,
    name: :stateful_mirror
end
