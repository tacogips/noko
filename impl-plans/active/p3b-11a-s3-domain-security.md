# IMPL-03B-CONT Wave 1: S3 Core, Config, Credfile, SigV4, Authz, Pagetoken & Protocol

**Plan ID**: `p3b-11a-s3-domain-security`
**Status**: In Progress
**Parent Plan**: `impl-plans/active/p3b-11-plugin-s3.md`
**Depends On**: `[]`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§§1.1–1.4 `IMPL-03B-DR-01`/`DR-05`, §5.1, §7.2(4)); `formal/NokoSpec/Plugins/SocialWebApple/S3AnydocPolicy.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the 7 pure-Rust S3 domain, configuration, credential-file, SigV4, authorization, pagination-token, and XML/routing protocol crates (`noko-plugin-s3-{core,config,credfile,sigv4,authz,pagetoken,protocol}`), pinning all shared public types and traits consumed in parallel by Wave 2 (`p3b-11b-s3-backend-posix`, `p3b-11c-s3-backends-remote`, `p3b-11d-s3-app-server`) and Wave 3 (`p3b-11e-s3-cli-manifest`).

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, any member `Cargo.toml`, `crates/foundation/noko-fsafe/`, or `crates/plugins/s3/noko-plugin.toml`.
- Do NOT pull `quick-xml`, `axum`, `aes-gcm`, `crc32c`, or `secrecy` (`IMPL-03B-DR-01`).
- Do NOT call `std::env::var*` in any library crate (`noko-archtest` EnvIsolation).
- Do NOT print `"gateway"` in user-facing error prose or descriptions (D12).
- Keep every Rust source file strictly under 1,000 lines and inherit workspace `unsafe_code = "forbid"`.

### Write Ownership

- **writePaths**: `crates/plugins/s3/core/src`, `crates/plugins/s3/core/tests`, `crates/plugins/s3/config/src`, `crates/plugins/s3/config/tests`, `crates/plugins/s3/credfile/src`, `crates/plugins/s3/credfile/tests`, `crates/plugins/s3/sigv4/src`, `crates/plugins/s3/sigv4/tests`, `crates/plugins/s3/authz/src`, `crates/plugins/s3/authz/tests`, `crates/plugins/s3/pagetoken/src`, `crates/plugins/s3/pagetoken/tests`, `crates/plugins/s3/protocol/src`, `crates/plugins/s3/protocol/tests`, `impl-plans/active/p3b-11a-s3-domain-security.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & Pinned Public Contracts

Imitate `crates/foundation/noko-fsafe/src/path.rs:valid_rel` / `check_owner_policy`, `crates/foundation/noko-redact/src/lib.rs`, and `crates/plugins/webhooky/verify/src/lib.rs` (for `ring` + `subtle::ConstantTimeEq`).

1. **`crates/plugins/s3/core/src/` (`noko-plugin-s3-core`)**:
   - Enums (`Serialize`/`Deserialize`/`Debug`/`Clone`/`Copy`/`PartialEq`/`Eq`):
     - `BackendKind { Posix, S3, Samba }`
     - `AddressingStyle { Path, VirtualHost }`
     - `Operation { ListBuckets, HeadBucket, ListObjectsV2, HeadObject, GetObject, PutObject, DeleteObject }`
     - `Capability { ConditionalReads, ConditionalWrites, RangeReads, ChecksumSha256, ChecksumCrc32c, PaginationTokens, DurabilityModes }`
     - `ChecksumAlgorithm { Sha256, Crc32c }`
     - `LayoutPolicy { ManagedPrivateLayout, SharedLocalDirectory }`
     - `DurabilityMode { Relaxed, Data, Strict }`
   - Validated newtypes & shared redacted credential types (pinned in `noko-plugin-s3-core` so `sigv4`, `pagetoken`, and `backend-upstream` can import them without depending on `credfile`, per `PREV-03`):
     - `BucketName::parse(&str) -> Result<Self, BackendError>` (3..=63 lowercase ASCII `[a-z0-9-]`, starts/ends alnum, no `..`, not IPv4 literal).
     - `ObjectKey::parse(&str) -> Result<Self, BackendError>` (non-empty, `<= 1024` UTF-8 bytes, validated via `noko_fsafe::valid_rel`, rejecting `..`, `.`, leading `/`, NUL).
     - `PrincipalId`, `VersionToken`, `EntityTag`.
     - `SecretBytes(Zeroizing<Vec<u8>>)` with redacted `Debug`/`Display` emitting `"[REDACTED]"`, `UpstreamCredentials { access_key_id: String, secret_access_key: SecretBytes }`, `InboundCredential { access_key_id: String, secret_access_key: SecretBytes, principal_id: PrincipalId }`, and `PaginationKeyRing { active_key_id: String, keys: BTreeMap<String, Zeroizing<[u8; 32]>> }`.
   - Transfer/query types: `ObjectMetadata`, `ByteRange { start: u64, end_inclusive: u64 }`, `ReadConditions`, `WriteConditions`, `ListRequest`, `ListPage`, `GetObjectResult`, `PutObjectRequest`, `ChunkReader` (enforcing `max_object_bytes` and `max_chunk_bytes`).
   - Pure-Rust Castagnoli CRC32C: `pub fn crc32c(data: &[u8]) -> u32` (polynomial `0x82F63B78`, verified against standard `"123456789"` -> `0xE3069283`).
   - 14-variant `BackendError`: `InvalidArgument`, `InvalidBucketName`, `InvalidObjectKey`, `NoSuchBucket`, `NoSuchKey`, `BucketAlreadyExists`, `PreconditionFailed`, `NotModified`, `InvalidRange`, `EntityTooLarge`, `ChecksumMismatch`, `AccessDenied`, `Unavailable`, `Internal`.
   - Object-safe async `pub trait Backend: Send + Sync` returning `Pin<Box<dyn Future<Output = Result<..., BackendError>> + Send + 'a>>` for `kind`, `capabilities`, `probe_ready`, `head_bucket`, `list_objects_v2`, `head_object`, `get_object`, `put_object`, `delete_object`, and `close`.
2. **`crates/plugins/s3/config/src/` (`noko-plugin-s3-config`)**:
   - `S3Config` JSON schema: `listener` (`bind_addr`, `tls_cert_path`, `tls_key_path`, `development_plaintext: bool` loopback-only), `limits` (`max_header_bytes`, `max_object_bytes`, `max_chunk_bytes`, `max_in_flight_bytes`, `max_concurrent_requests`, `max_xml_bytes`, `max_recovery_commits` default 10_000), `addressing_styles`, `virtual_host_suffixes`, `accepted_sigv4_regions` (default `["us-east-1"]`), `health`, `telemetry`, `credentials`, `authorization`, `backend: BackendConfig` (`Posix(PosixBackendConfig)` with `root_dir`, `layout_policy`, `durability_mode`; `S3(UpstreamBackendConfig)` with `endpoint`, `region`, `ca_cert_path`, `staging_dir`; `Samba(SmbBackendConfig)` with `server`, `share`, `domain`, `root_prefix`).
   - `FsInspector` using `noko_fsafe` (`O_NOFOLLOW`, owner == euid, mode mask, same-fs check), `load_from_path(&Path) -> Result<S3Config, ConfigError>`, `validate(&self) -> Result<(), ConfigError>`.
3. **`crates/plugins/s3/credfile/src/` (`noko-plugin-s3-credfile`)**:
   - Re-exports `pub use noko_plugin_s3_core::{InboundCredential, PaginationKeyRing, SecretBytes, UpstreamCredentials};` and provides `InboundCredentialStore` plus `load_inbound_file`, `load_upstream_file`, and `load_pagination_file`.
   - Owner-only `0600` JSON file providers (`version: 1`): inbound `records[]` (`access_key_id`, `secret_access_key` >= 16 bytes, `principal_id`), upstream `active` (`access_key_id`, `secret_access_key`), pagination `active_key_id` + 32-byte base64/hex AES-256-GCM keys. Zero credential env vars.
4. **`crates/plugins/s3/sigv4/src/` (`noko-plugin-s3-sigv4`)**:
   - Single shared raw `RawPath`/`RawQuery` S3 canonicalizer (single URI encoding, never re-normalizing `%2F` or dot segments).
   - `PayloadPolicy { UnsignedPayload, Sha256Hex64(String), Streaming, Other(String) }`, `verify_sigv4_policy` matching `S3AnydocPolicy.lean` (`skew <= 900s`, `presigned_ttl <= 604_800s`, region in `accepted_regions`, only `UnsignedPayload` or `Sha256Hex64`; `STREAMING-*` -> `InvalidPayloadPolicy`).
   - Inbound header & presigned verifier + upstream signer using `ring::hmac::HMAC_SHA256` and `subtle::ConstantTimeEq`.
5. **`crates/plugins/s3/authz/src/` (`noko-plugin-s3-authz`)**:
   - Default-deny `AuthorizationPolicy` (caps: `10_000` principals, `100_000` grants); exact `(principal, operation, bucket, optional key_prefix)` matching; LIST prefix containment requires requested prefix to be contained within grant prefix.
6. **`crates/plugins/s3/pagetoken/src/` (`noko-plugin-s3-pagetoken`)**:
   - `PageTokenScope { backend, principal, operation, bucket, grant_prefix, requested_prefix, delimiter }` + `PageTokenCodec` over `ring::aead::AES_256_GCM`.
   - Wire format: `base64url(keyID).base64url(nonce(12) || ct || tag(16))` (canonical unpadded base64url, `<= 16 KiB`, `900s` TTL, AAD/payload bound to all 7 scope fields + `expires_at`, rejecting `now > expires_at` or any mutated field).
7. **`crates/plugins/s3/protocol/src/` (`noko-plugin-s3-protocol`)**:
   - Path/virtual-host addressing resolver (`resolve_target`), operation router (`route_request`), safe pure-Rust S3 XML response/error encoder (escaping `&`, `<`, `>`, `"`, `'`), and bounded pure-Rust ListObjectsV2 XML parser (`parse_list_objects_v2_xml`) rejecting `<!DOCTYPE`, `<!ENTITY`, and inputs `> max_xml_bytes`.

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Never normalize `RawPath` before SigV4 canonicalization. Never accept non-canonical/padded base64url in `pagetoken`. Never leak raw secret bytes in `Debug`, `Display`, or error messages. Reject non-loopback `development_plaintext = true` in `S3Config::validate`.
- **Required Tests** (`proptest` + unit, mapping 1:1 to `S3AnydocPolicy.lean`):
  - `ObjectKey::parse` with `..`, `.`, leading `/`, or NUL -> `Err(BackendError::InvalidObjectKey)` (`s3_valid_key_contained_in_bucket`).
  - `crc32c(b"123456789") == 0xE3069283`.
  - `credfile` with mode `0644`, wrong `version`, or secret `< 16` bytes -> rejected; `Debug`/`Display` never contains secret sentinel.
  - `sigv4` `STREAMING-AWS4-HMAC-SHA256-PAYLOAD`, `|skew| > 900`, `presigned_ttl > 604_800`, unaccepted region, or 1-bit signature tamper -> rejected (`s3_streaming_payload_always_rejected`, `s3_skew_and_presigned_bounds`); roundtrip `sign_upstream_request` -> `verify_inbound_header` succeeds.
  - `authz` empty grant list -> denies all `(principal, op, bucket, key)` (`s3_authz_default_deny`); LIST outside grant prefix -> denied.
  - `pagetoken` mutating any 1 of 7 scope fields, tampering ciphertext/keyID, non-canonical base64url, `> 16 KiB`, or `now > expires_at` -> rejected (`s3_pagetoken_scope_exact`).
  - `protocol` XML containing `<!DOCTYPE` or `<!ENTITY` or exceeding `max_xml_bytes` -> rejected; special characters in keys properly XML-escaped.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-s3-core -p noko-plugin-s3-config -p noko-plugin-s3-credfile -p noko-plugin-s3-sigv4 -p noko-plugin-s3-authz -p noko-plugin-s3-pagetoken -p noko-plugin-s3-protocol -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-s3-core -p noko-plugin-s3-config -p noko-plugin-s3-credfile -p noko-plugin-s3-sigv4 -p noko-plugin-s3-authz -p noko-plugin-s3-pagetoken -p noko-plugin-s3-protocol --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-s3-core -p noko-plugin-s3-config -p noko-plugin-s3-credfile -p noko-plugin-s3-sigv4 -p noko-plugin-s3-authz -p noko-plugin-s3-pagetoken -p noko-plugin-s3-protocol --locked` -> exit 0.

- [x] All 7 S3 domain/security/protocol crates implemented (`< 1000` lines/file, `unsafe_code = "forbid"`, zero ambient `std::env`).
- [x] All `S3AnydocPolicy.lean` invariant tests, `proptest` suites, and verification commands pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B-CONT` Wave 1.

### Session: 2026-11-29 implementation
- **Status**: In progress. Implemented initial core, config, credential, SigV4, authorization, pagination, and protocol APIs and focused invariant tests.
- **Self-check**: Config health, telemetry, credentials, and authorization currently use generic JSON values and require a complete validated model. Backend-specific filesystem validation requires assessment against the accepted config contract.
- **Verification**: Scoped format and clippy passed; scoped locked nextest passed 23 tests. Complete logs are in the plan-local evidence directory.
- **Next**: Complete the config model and validation before marking completion. Formal review and integration remain downstream.

### Session: 2026-11-29 continuation
- **Status**: Implementation and scoped verification complete; formal review remains downstream.
- **Changes**: Replaced generic configuration sections with typed health, telemetry, credential-file and default-deny authorization models; validated grants and backend values and added regression tests.
- **Verification**: Scoped format and locked clippy passed; locked nextest passed 25 tests. Logs are in the plan-local evidence directory.

### Session: 2026-11-29 test-integrity revision
- **TI-P3B11A-01**: Corrected presigned future-skew handling and added lifetime, expiry, skew, TTL and streaming-header regressions.
- **TI-P3B11A-02**: Replaced the workspace target fixture with a canonical temporary directory and tested secure configuration loading, mode, symlink and invalid-input rejection.
- **Verification**: Scoped format and locked clippy passed; locked nextest passed 28 tests. Logs are in the plan-local evidence directory. Independent review remains downstream.
