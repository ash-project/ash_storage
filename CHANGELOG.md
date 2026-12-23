# Changelog

## [v0.1.0] - Unreleased

### Added

- Initial project setup
- Server-side checksum verification on upload (S3, Azure)
- Chunked downloads with `AshStorage.Operations.stream_download/2`
- `AshStorage.Service.Disk` streams from the filesystem,
  with a `:chunk_size` service option (default `65_536`)
- `AshStorage.Service.S3` accepts a `:public_base_url` option, so public file
  URLs can point at a CDN or a custom domain instead of the S3 endpoint

### Fixed

- A service's `upload/3` now gets the content type and filename of a
  variant, as it does for the primary
  upload. Previously both were `nil` for every variant upload, so any
  service that forwards them onto the underlying object — `AshStorage.Service.S3`
  setting the `Content-Type` header, for instance — silently lost them for
  variants specifically, uploading them as `binary/octet-stream` regardless
  of their real type.
- `AshStorage.Operations.prepare_direct_upload/3` now uses the attachment's
  `path` for the blob's key, as a server-side attach does. Previously it
  ignored `path` and fell back to the tenant prefix. Direct uploads have no
  parent action, so `path` is called with a `nil` changeset; use `ctx.actor`
  and `ctx.tenant` for a `path` that works in both flows.
