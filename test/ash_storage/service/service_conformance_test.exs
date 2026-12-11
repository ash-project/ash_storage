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
