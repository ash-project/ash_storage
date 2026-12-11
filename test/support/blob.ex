defmodule AshStorage.Test.Blob do
  @moduledoc false
  # The blob resource of the shared test hosts. A host whose service a test
  # redefines in config names a service that no other host names
  # (`:configurable`, `:variant`), so that redefining it changes no other host.
  use Ash.Resource,
    domain: AshStorage.Test.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshStorage.BlobResource],
    otp_app: :ash_storage

  ets do
    private? true
  end

  blob do
    signing_secret "ash-storage-test-signing-secret-0123456789"
  end

  services do
    service :test, {AshStorage.Service.Test, []}
    service :refusing, {AshStorage.Test.RefusingUploadService, []}
    service :failing_delete, {AshStorage.Test.FailingDeleteService, []}
    service :configurable, {AshStorage.Service.Test, []}
    # where blobs of `:configurable` lived before, in ServiceConfigChangeTest
    service :archive, {AshStorage.Service.Test, []}
    service :variant, {AshStorage.Service.Test, []}

    # Mirrors between the default test store and named ones
    service :mirror_integration_primary,
            {AshStorage.Service.Test, name: :mirror_integration_primary}

    service :mirror_integration_secondary,
            {AshStorage.Service.Test, name: :mirror_integration_secondary}

    service :documents_mirror_a, {AshStorage.Service.Test, name: :documents_mirror_a}
    service :documents_mirror_b, {AshStorage.Service.Test, name: :documents_mirror_b}
    service :legacy_mirror_a, {AshStorage.Service.Test, name: :legacy_mirror_a}
    service :legacy_mirror_b, {AshStorage.Service.Test, name: :legacy_mirror_b}

    service :mirrored,
            {AshStorage.Service.Mirror,
             primary: :test, mirrors: [:mirror_integration_primary, :mirror_integration_secondary]}

    service :mirrored_documents,
            {AshStorage.Service.Mirror,
             primary: :test, mirrors: [:documents_mirror_a, :documents_mirror_b]}

    service :legacy_mirror,
            {AshStorage.Service.Mirror,
             primary: :test, mirrors: [:legacy_mirror_a, :legacy_mirror_b]}

    service :no_head, {AshStorage.Test.NoHeadService, []}
    service :multipart_etag, {AshStorage.Test.MultipartEtagService, []}
    service :actor_required, {AshStorage.Test.ActorRequiredService, []}
    service :checksum_verifying, {AshStorage.Test.ChecksumVerifyingService, []}
    service :extra_attrs, {AshStorage.Test.ExtraAttrsService, []}

    # services that tests define
    service :purging, {AshStorage.AttributeVisibilityTest.PurgingService, []}
    service :counting, {AshStorage.DirectUploadTest.CountingService, []}
    service :form, {AshStorage.DirectUploadTest.FormService, []}
    service :reporting_bare, {AshStorage.ChecksumTest.ReportingService, report: :bare}
    service :reporting_unknown, {AshStorage.ChecksumTest.ReportingService, report: :unknown}
  end

  attributes do
    uuid_primary_key :id
  end
end
