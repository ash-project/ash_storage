defmodule AshStorage.Service.DiskConformanceTest do
  use AshStorage.Test.ServiceConformance,
    service: fn ->
      root = Path.join(System.tmp_dir!(), "ash_storage_disk_conformance")
      {AshStorage.Service.Disk, root: root, base_url: "/files"}
    end
end

defmodule AshStorage.Service.TestConformanceTest do
  use AshStorage.Test.ServiceConformance,
    service: {AshStorage.Service.Test, name: :conformance}
end

defmodule AshStorage.Service.MirrorConformanceTest do
  # The Mirror over the default test store and two named ones
  use AshStorage.Test.ServiceConformance,
    service: fn -> AshStorage.Services.fetch!(AshStorage.Test.Blob, :mirrored) end,
    blob_resource: AshStorage.Test.Blob,
    name: :mirrored
end

defmodule AshStorage.Service.StatefulConformanceTest do
  # A service that keeps a state for each file
  use AshStorage.Test.ServiceConformance, service: {AshStorage.Test.StatefulService, []}
end

defmodule AshStorage.Service.StatefulMirrorConformanceTest do
  # A Mirror whose mirror keeps a state for each file
  use AshStorage.Test.ServiceConformance,
    service: fn -> AshStorage.Services.fetch!(AshStorage.Test.Blob, :stateful_mirror) end,
    blob_resource: AshStorage.Test.Blob,
    name: :stateful_mirror
end
