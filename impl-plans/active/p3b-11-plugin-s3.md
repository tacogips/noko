# IMPL-03B Wave 4: S3 Official Plugin (`crates/plugins/s3`, `bins/noko-s3`)

**Plan ID**: `p3b-11-plugin-s3`
**Status**: Ready
**Parent Umbrella**: `impl-plans/active/p3-plugin-s3-anydoc.md`
**Depends On**: `p3b-02b-scaffold-web-storage-apple`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.2–§1.4 `IMPL-03B-DR-01`/`DR-04`, §5.1, §7.2(4), §8 W4-D21-10); `formal/NokoSpec/Plugins/SocialWebApple/S3AnydocPolicy.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the S3 official plugin (`noko-plugin-s3-{core,config,credfile,sigv4,authz,pagetoken,protocol,backend-posix,backend-upstream,backend-smb,app,server,cli}`) and standalone/plugin binary (`bins/noko-s3`), including SigV4 raw-path verification/signing, default-deny authorization, `ring` AES-256-GCM pagination tokens, pure-Rust S3 XML & Castagnoli CRC32C (`IMPL-03B-DR-01`), S3's own safe `rustix::fs` fd-relative `PosixCommitOps` + `SyncTraceHook` durability seam for `relaxed`/`data`/`strict` (`IMPL-03B-DR-04`, W4-D21-10), upstream/SMB backends, and bounded HTTP/1.1 `hyper`/`hyper-util` server with `CancellationToken` + `JoinSet` drain before backend close.

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or `crates/foundation/noko-fsafe/`.
- Do NOT pull `quick-xml`, `axum`, `aes-gcm`, `crc32c`, or `secrecy` (`IMPL-03B-DR-01`).
- Do NOT print `"gateway"` in user-facing CLI help, errors, or manifest descriptions (internal `.s3-gateway-*` disk compatibility constants and `/.well-known/s3-gateway/` routes remain strictly internal).

### Write Ownership

- **writePaths**: `crates/plugins/s3/noko-plugin.toml`, `crates/plugins/s3/core/src`, `crates/plugins/s3/core/tests`, `crates/plugins/s3/config/src`, `crates/plugins/s3/config/tests`, `crates/plugins/s3/credfile/src`, `crates/plugins/s3/credfile/tests`, `crates/plugins/s3/sigv4/src`, `crates/plugins/s3/sigv4/tests`, `crates/plugins/s3/authz/src`, `crates/plugins/s3/authz/tests`, `crates/plugins/s3/pagetoken/src`, `crates/plugins/s3/pagetoken/tests`, `crates/plugins/s3/protocol/src`, `crates/plugins/s3/protocol/tests`, `crates/plugins/s3/backend-posix/src`, `crates/plugins/s3/backend-posix/tests`, `crates/plugins/s3/backend-upstream/src`, `crates/plugins/s3/backend-upstream/tests`, `crates/plugins/s3/backend-smb/src`, `crates/plugins/s3/backend-smb/tests`, `crates/plugins/s3/app/src`, `crates/plugins/s3/app/tests`, `crates/plugins/s3/server/src`, `crates/plugins/s3/server/tests`, `crates/plugins/s3/cli/src`, `crates/plugins/s3/cli/tests`, `bins/noko-s3/src`, `impl-plans/active/p3b-11-plugin-s3.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/foundation/noko-fsafe/src/root.rs` (for safe `rustix::fs` fd-relative patterns) and `crates/foundation/noko-httpx/src/client.rs` (for `hyper`/`tokio-rustls`).

1. **`core` + `config` + `credfile`**:
   - Enums (`BackendKind::{Posix, S3, Samba}`, `AddressingStyle::{Path, VirtualHost}`, `Operation`, `Capability`, `ChecksumAlgorithm::{Sha256, Crc32c}`, `LayoutPolicy::{ManagedPrivateLayout, SharedLocalDirectory}`, `DurabilityMode::{Relaxed, Data, Strict}`), validated newtypes (`BucketName`, `ObjectKey` validated via `noko-fsafe::valid_rel`, `PrincipalId`, `VersionToken`, `EntityTag`), `ObjectMetadata`, `ByteRange`, `ReadConditions`, `WriteConditions`, `ChunkReader`, pure-Rust Castagnoli `crc32c`, `Backend` trait (object-safe `Pin<Box<dyn Future>>`), 14-variant `BackendError`.
   - `config`: JSON config validation (`listener`, `limits`, `addressingStyles`, `virtualHostSuffixes`, `acceptedSigV4Regions` default `["us-east-1"]`, `health`, `telemetry`, `credentials`, `authorization`, `backend`), `FsInspector` over `noko-fsafe`.
   - `credfile`: `0600` owner-only file providers (`version: 1`; inbound `records[]` secret >= 16 bytes, upstream `active`, pagination `activeKeyID` + 32-byte keys; zero credential env vars; `Zeroizing<Vec<u8>>` redacted `Debug`/`Display`).
2. **`sigv4` + `authz` + `pagetoken` + `protocol`**:
   - `sigv4`: raw `RawPath`/`RawQuery` canonicalizer (single S3 URI encoding, never re-normalized), inbound header & presigned verifier + upstream signer (`ring::hmac::HMAC_SHA256` + `subtle::ConstantTimeEq`), `UNSIGNED-PAYLOAD` or 64-lowercase-hex (`STREAMING-*` -> `InvalidPayloadPolicy`), `MaximumClockSkew = 900s`, `MaximumPresignedLifetime = 604_800s`, accepted regions check.
   - `authz`: default-deny `AuthorizationPolicy` (10,000 principals / 100,000 grants cap; op + bucket + optional key prefix; LIST prefix containment).
   - `pagetoken`: `ring::aead::AES_256_GCM` tokens (`base64url(keyID).base64url(nonce(12) || ct || tag(16))`, canonical unpadded base64url, 16 KiB max, 900s TTL, bound to all 7 scope fields `(backend, principal, operation, bucket, grantPrefix, requestedPrefix, delimiter)`).
   - `protocol`: path/virtual-host addressing resolver, operation router, safe pure-Rust S3 XML response/error encoder (with proper XML escaping).
3. **`backend-posix` (`IMPL-03B-DR-04` / W4-D21-10)** + **`backend-upstream`** + **`backend-smb`**:
   - `backend-posix`: fd-pinned `Mapper` using `noko-fsafe` lexical validation (`split_rel`, `valid_rel`, `check_owner_policy`) + S3-owned safe `rustix::fs` fd-relative **`PosixCommitOps`** + **`SyncTraceHook`** (under `unsafe_code = "forbid"`):
     - `DurabilityMode::Relaxed`: `openat(O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC)` staging -> `write` -> `renameat` (`SyncEvent::PublishRename`) -> ack (zero `fsync`).
     - `DurabilityMode::Data`: staging `write` -> `fsync(staging_fd)` (`SyncEvent::FileSync`; failure aborts before `renameat`, unlinks staging, returns error without ack) -> `renameat` (`SyncEvent::PublishRename`) -> ack (zero dir `fsync`).
     - `DurabilityMode::Strict`: staging `write` -> `fsync(staging_fd)` (`SyncEvent::FileSync`) -> `renameat` (`SyncEvent::PublishRename`) -> `fsync(parent_dir_fd)` (`SyncEvent::DirSync`; failure returns error without ack, leaving recovery to `RecoverPendingCommits`) -> ack.
     - Reserved internal compatibility dirs (`.s3-gateway-objects`, `.s3-gateway-staging`, `.s3-gateway-commits`, `.s3-gateway-<uuid>.tmp`), `FileIdentity`, sidecar metadata & commit records, `RecoverPendingCommits` (default cap 10,000), `FaultInjector` (3 crash points + injectable sync failures), per-key write serialization.
   - `backend-upstream`: pinned TLS 1.2+ `noko-httpx`/`rustls` client (`RefuseRedirects`, custom CA), `0600` staging file in `0700` dir removed on exit, pure-Rust bounded ListObjectsV2 XML parser rejecting `<!DOCTYPE`/`<!ENTITY` under `MaximumXMLBytes`.
   - `backend-smb`: cross-platform SMB2/3 client behind testable `Share` trait.
4. **`app` + `server` + `cli` + `bins/noko-s3`**:
   - `Application::handle` pipeline (`health -> route -> sigv4 -> authorize -> headers -> service -> encode`), single in-flight readiness probe gate, serialized JSONL telemetry (zero bucket/key/principal/headers).
   - Bounded HTTP/1.1 `hyper`/`hyper-util` server (TLS 1.2+ or loopback-only `DevelopmentPlaintext`, `MaximumHeaderBytes`, header count cap `max(1, min(1024, max_header/2))`, `MaximumObjectBytes`, `MaximumChunkBytes`, `MaximumInFlightBytes`, `MaximumConcurrentRequests`, `CancellationToken` -> stop accept -> drain in-flight `JoinSet` -> close backend handles).
   - CLI: `noko-s3 --help | --version | serve --config <path> | check --config <path>`.

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Do NOT route `PosixCommitOps` through `noko-fsafe::Root::write_atomic` (it unconditionally syncs both file and dir regardless of `DurabilityMode`). Execute actual `rustix::fs` `openat`/`fsync`/`renameat`/`unlinkat` per mode and emit `SyncTraceHook` at the real syscall boundary.
- **Required Tests** (mapping 1:1 to `S3AnydocPolicy.lean` + `proptest`):
  - Object key with `..` / NUL / leading `/` -> rejected, never escapes bucket root (`s3_valid_key_contained_in_bucket`).
  - SigV4 `STREAMING-*`, `|skew| > 900`, `presignedTtl > 604800`, or unaccepted region -> rejected (`s3_streaming_payload_always_rejected`, `s3_skew_and_presigned_bounds`).
  - Empty grant list -> denies all `(principal, op, bucket, key)` (`s3_authz_default_deny`).
  - Page token with any 1 of 7 scope fields mutated or `now > expiresAt` -> rejected (`s3_pagetoken_scope_exact`).
  - `PosixCommitOps` durability traces: `Relaxed` -> `[PublishRename]`; `Data` -> `[FileSync, PublishRename]`; `Strict` -> `[FileSync, PublishRename, DirSync]`; injected `FileSync` or `DirSync` failure -> commit returns `Err` without ack; all 3 crash points recovered cleanly by `RecoverPendingCommits`.
  - Server shutdown with in-flight request -> stops accept, drains `JoinSet`, THEN closes backend handles.
  - Upstream ListObjectsV2 XML containing `<!DOCTYPE`/`<!ENTITY` -> rejected.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-s3-core -p noko-plugin-s3-config -p noko-plugin-s3-credfile -p noko-plugin-s3-sigv4 -p noko-plugin-s3-authz -p noko-plugin-s3-pagetoken -p noko-plugin-s3-protocol -p noko-plugin-s3-backend-posix -p noko-plugin-s3-backend-upstream -p noko-plugin-s3-backend-smb -p noko-plugin-s3-app -p noko-plugin-s3-server -p noko-plugin-s3-cli -p noko-s3 -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-s3-core -p noko-plugin-s3-config -p noko-plugin-s3-credfile -p noko-plugin-s3-sigv4 -p noko-plugin-s3-authz -p noko-plugin-s3-pagetoken -p noko-plugin-s3-protocol -p noko-plugin-s3-backend-posix -p noko-plugin-s3-backend-upstream -p noko-plugin-s3-backend-smb -p noko-plugin-s3-app -p noko-plugin-s3-server -p noko-plugin-s3-cli -p noko-s3 --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-s3-core -p noko-plugin-s3-config -p noko-plugin-s3-credfile -p noko-plugin-s3-sigv4 -p noko-plugin-s3-authz -p noko-plugin-s3-pagetoken -p noko-plugin-s3-protocol -p noko-plugin-s3-backend-posix -p noko-plugin-s3-backend-upstream -p noko-plugin-s3-backend-smb -p noko-plugin-s3-app -p noko-plugin-s3-server -p noko-plugin-s3-cli -p noko-s3 --locked` -> exit 0.

- [ ] All 13 S3 library crates and `bins/noko-s3` implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [ ] All durability-mode syscall trace tests, crash recovery tests, shutdown ordering tests, and Lean-invariant tests pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 4.
