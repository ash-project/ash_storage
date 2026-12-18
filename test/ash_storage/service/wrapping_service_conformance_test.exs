defmodule AshStorage.Service.WrappingServiceConformance do
  @moduledoc false
  # The services the suite runs on: a service that wraps another one, alone,
  # without `:logical_checksum`, over a Mirror, under a Mirror, and over
  # another wrapper
  use AshStorage.Test.StorageResources,
    attachment: false,
    services: [
      plain: {AshStorage.Service.Test, name: :wrapping_conformance_plain},
      copy: {AshStorage.Service.Test, name: :wrapping_conformance_copy},
      wrapped: {AshStorage.Test.WrappingService, inner: :plain},
      unsummed: {AshStorage.Test.WrappingService, inner: :plain, checksum?: false},
      mirror: {AshStorage.Service.Mirror, primary: :plain, mirrors: [:copy]},
      over_mirror: {AshStorage.Test.WrappingService, inner: :mirror},
      wrapped_copy: {AshStorage.Test.WrappingService, inner: :copy},
      under_mirror: {AshStorage.Service.Mirror, primary: :wrapped, mirrors: [:wrapped_copy]},
      over_wrapped: {AshStorage.Test.WrappingService, inner: :wrapped}
    ]

  @doc "The definition of `name`, with the stores it reaches emptied."
  def service(name) do
    for store <- [:wrapping_conformance_plain, :wrapping_conformance_copy],
        do: AshStorage.Service.Test.reset!(name: store)

    AshStorage.Services.fetch!(__MODULE__.Blob, name)
  end
end

defmodule AshStorage.Service.WrappingServiceConformanceTest.Wrapped do
  use AshStorage.Service.Conformance,
    blob_resource: AshStorage.Service.WrappingServiceConformance.Blob,
    name: :wrapped,
    service: fn -> AshStorage.Service.WrappingServiceConformance.service(:wrapped) end
end

defmodule AshStorage.Service.WrappingServiceConformanceTest.Unsummed do
  use AshStorage.Service.Conformance,
    blob_resource: AshStorage.Service.WrappingServiceConformance.Blob,
    name: :unsummed,
    service: fn -> AshStorage.Service.WrappingServiceConformance.service(:unsummed) end
end

defmodule AshStorage.Service.WrappingServiceConformanceTest.OverMirror do
  use AshStorage.Service.Conformance,
    blob_resource: AshStorage.Service.WrappingServiceConformance.Blob,
    name: :over_mirror,
    service: fn -> AshStorage.Service.WrappingServiceConformance.service(:over_mirror) end
end

defmodule AshStorage.Service.WrappingServiceConformanceTest.UnderMirror do
  use AshStorage.Service.Conformance,
    blob_resource: AshStorage.Service.WrappingServiceConformance.Blob,
    name: :under_mirror,
    service: fn -> AshStorage.Service.WrappingServiceConformance.service(:under_mirror) end
end

defmodule AshStorage.Service.WrappingServiceConformanceTest.OverWrapped do
  use AshStorage.Service.Conformance,
    blob_resource: AshStorage.Service.WrappingServiceConformance.Blob,
    name: :over_wrapped,
    service: fn -> AshStorage.Service.WrappingServiceConformance.service(:over_wrapped) end
end
