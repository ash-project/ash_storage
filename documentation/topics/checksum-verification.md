# Checksum verification

AshStorage keeps two checksums apart:

- **The logical checksum** is of the bytes the application handed over.
  The library computes it, a SHA-256, stores it on the blob's row as
  `"sha256:<base64>"`, and verifies a download against it.
- **The transfer checksum** is how one upload is verified on its way into
  a service. The service picks the algorithm; the library gives it the
  source of the upload, which carries the SHA-256 and computes an MD5 on
  request (`AshStorage.Service.Source.checksum/2`).

This page says what is verified, when, and what is still planned.

## The checksum on the row

A blob's `checksum` names its algorithm: `"sha256:<base64>"` or
`"md5:<base64>"`. For a file the library uploads, from an attach, a file
argument or a variant, it is the SHA-256 the library computes from the
bytes it was given. A direct upload's is the MD5 the client declared, or
what the service reported when the upload was confirmed. A value without a
tag, written before the tag existed, is read as an MD5, and rows written
before keep their value. A value with any other tag cannot be read: a
download of that blob fails with `AshStorage.Error.Invalid`, the reason
`:unknown_checksum_algorithm`, rather than skip the check.

### Services that do not grant `:logical_checksum`

The library stores a checksum only for a service that grants the
`:logical_checksum` capability; the bundled services do, and a Mirror does
when every child does. For any other service the blob's row holds no
checksum: not after an upload, not after the confirmation of a direct
upload, which still checks a declared checksum against the service, and
not for the blob's variants. Its downloads are not verified by the
library. The source the service's `upload/3` gets carries the SHA-256
either way.

## Uploads the library makes

`Operations.attach`, file arguments and variants hand the service an
`AshStorage.Service.Source`. Each bundled service checks the bytes on
their way in with the algorithm it supports, and refuses an upload that
does not match with `AshStorage.Error.ChecksumMismatch`, storing nothing:

| Service | In transit, at `upload/3` | Refusal | `head/2` reports |
|---|---|---|---|
| S3 | `x-amz-checksum-sha256` from the source, on the single `PUT` | S3 answers `400 BadDigest` | the object's SHA-256 when S3 holds one for the whole object; else the MD5 of an ETag of 32 hex digits; else none |
| AzureBlob | `Content-MD5` of the bytes, after checking them against the source's SHA-256 | Azure answers `400 Md5Mismatch` | the blob's `Content-MD5` as an MD5, or none |
| Disk | writes to a temporary file, hashing what it writes, and renames it over the key on a match | the temporary file is removed | the SHA-256, by reading the file |
| Test | compares the SHA-256 of what it would store | nothing is stored | the MD5, as S3 does for an object a client uploaded |
| Mirror | each child its way | the child's error | what the first child that has the key reports |

For Azure the MD5 is also sent as `x-ms-blob-content-md5`, which keeps it
as a blob property, so that `head/2` reports it later.

## Direct uploads

`AshStorage.Operations.prepare_direct_upload/3` creates a blob row with the
caller's `:checksum` (or none), stored tagged: a bare base64 MD5 is taken
as `"md5:<base64>"`. A declared checksum that the service's target will not
be verified against is refused there with an `Ash.Error.Changes.InvalidArgument` on `:checksum`,
before the client uploads; which ones each bundled service takes is listed
in [Direct uploads](direct-uploads.md). The client uploads to the signed
URL, then passes the signed blob id to a create or update action, which
confirms the upload with `head/2` before it attaches the blob:

| Declared on the row | `head/2` reports | Result |
|---|---|---|
| nothing | nothing | stored, no checksum |
| nothing | a checksum | stored with it, tagged |
| algorithm A | A, equal | stored |
| algorithm A | A, different | `AshStorage.Error.ChecksumMismatch`; the upload is deleted and its row stays pending |
| algorithm A | another algorithm, or nothing | `AshStorage.Error.ChecksumMismatch` with `actual: nil`; the upload is deleted and its row stays pending |

The size and the content type are compared as well; see [What the attach
compares](direct-uploads.md#what-the-attach-compares).

A blob that is stored already, attached to a second record, was confirmed
when it became stored. It is compared again where the service reports its
algorithm, so a file replaced since is refused, and passes where the
service reports another algorithm or none: a blob the library stored on
Azure, or a row written before 1.0 with an MD5 on Disk.

Two real-world cases give a `head/2` with no checksum:

- **S3 multipart objects.** The ETag has a `-N` suffix (`"abc123-2"`): it
  is `md5(concat(part_md5s)) + "-N"`, not the body's MD5.
- **Azure blobs uploaded externally** without `x-ms-blob-content-md5`.
  Azure returns `Content-MD5` only when the property was set at upload.

## Downloads

`AshStorage.Operations.download/2` checks the bytes the service returns
against `blob.checksum`, in the algorithm it names, and returns
`{:error, %AshStorage.Error.ChecksumMismatch{}}` if they disagree. Internal
callers (analyzers, variant generation) use it. A service's `stream/3`
does not verify.

`AshStorage.Plug.Blobs` deliberately does NOT verify. The plug sends
bytes to the client as it reads them; a checksum mismatch found at the
end could only close the connection after the whole body was sent, worse
than serving the bytes uncheckable.

`AshStorage.Operations.stream_download/2` does not verify either: a
chunked body cannot be hashed before the caller has seen part of it.

## Multipart / block-based uploads (planned)

Server-side verification today assumes a single PUT — the body fits in
one request and `Content-MD5` hashes the whole thing. S3 caps single-PUT
at 5 GB; Azure caps `Put Blob` at 5000 MiB and recommends keeping it
under 256 MiB. Larger files require multipart (S3) or block uploads
(Azure). This is on the roadmap; the verification strategy below is
locked in so the implementation can follow it directly.

### S3 multipart

- **Per-part `Content-MD5`** on every `UploadPart`. S3 verifies each part
  independently and rejects with `400 BadDigest` on any mismatch.
- **On `CompleteMultipartUpload`**, locally recompute the expected
  multipart ETag: `md5(concat(part_md5_raw_bytes)) + "-N"` where N is
  the part count. Compare to the response ETag. Or use S3's additional
  checksums (`x-amz-checksum-sha256` per part), as the single `PUT` does.

### Azure block uploads

- **Per-block `Content-MD5`** on every `Put Block`. Azure verifies each
  block.
- **On `Put Block List`**, set `x-ms-blob-content-md5` from the locally
  streamed full-body MD5. Azure persists this but does NOT verify it on
  the assembly call — verification is request-time only, per-block. The
  persisted property is for download-side verification later.

### Streaming hash

To avoid materializing the full body just to compute the whole-blob MD5,
multipart uploads will use `:crypto.hash_init(:md5)` and
`:crypto.hash_update/2` per chunk. Today the attach action and the
file-argument change read the whole input into memory — this is the biggest refactor multipart will
require. The `upload/3` callback signature will need a streaming
variant, or a higher-level wrapper will sit in front of it.

### Switch-over threshold

Default proposal: switch to multipart at `byte_size > 256 MiB` with
`16 MiB` parts. Configurable per-service via service_opts.

### Backward compatibility

Services that don't implement the multipart variant should refuse files
exceeding the threshold with a clear error rather than silently splitting
or single-PUT-ing too-large bodies.

## Multipart-ETag surprise

If you're attaching pre-existing S3 blobs (uploaded before this library
got involved) and some are multipart, the auto-confirm logic above will
either fail or attach with no checksum depending on whether you provided
an expected checksum. This is by design — silently linking unverifiable
blobs would be worse. The code comment near `lib/ash_storage/service/s3.ex`
flags the single-PUT-only assumption explicitly.
