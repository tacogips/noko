# IMPL-03B-CONT Wave 2: S3 Upstream & SMB Remote Backends

**Plan ID**: `p3b-11c-s3-backends-remote`
**Status**: In Progress
**Parent Plan**: `impl-plans/active/p3b-11-plugin-s3.md`
**Depends On**: `["p3b-11a-s3-domain-security"]`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.4 `IMPL-03B-DR-01`, §5.1)

---

## 1. Intent, Context, and Non-Goals

Implement the two remote S3 storage backends in parallel with POSIX and server work:
1. `crates/plugins/s3/backend-upstream` (`noko-plugin-s3-backend-upstream`): pinned TLS 1.2+ `noko-httpx`/`rustls` S3 upstream client (`RefuseRedirects`, optional custom CA, bounded headers), `0600` staging file in `0700` dir removed on every exit path for SHA-256/content-length computation, SigV4 upstream signing via `noko-plugin-s3-sigv4`, and pure-Rust bounded ListObjectsV2 XML parsing via `noko-plugin-s3-protocol` rejecting `<!DOCTYPE`/`<!ENTITY`.
2. `crates/plugins/s3/backend-smb` (`noko-plugin-s3-backend-smb`): cross-platform SMB2/3 client behind an object-safe testable `Share` trait implementing `noko_plugin_s3_core::Backend` on both macOS and Linux.

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or pull `quick-xml` or uncached SMB crates.
- Do NOT make live network calls in default offline tests (use `wiremock` / injected fake `Share`).
- Keep every Rust source file strictly under 1,000 lines and inherit workspace `unsafe_code = "forbid"`.

### Write Ownership

- **writePaths**: `crates/plugins/s3/backend-upstream/src`, `crates/plugins/s3/backend-upstream/tests`, `crates/plugins/s3/backend-smb/src`, `crates/plugins/s3/backend-smb/tests`, `impl-plans/active/p3b-11c-s3-backends-remote.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/foundation/noko-httpx/src/client.rs` (TLS 1.2+ `rustls` + `RefuseRedirects`) and `crates/foundation/noko-fsafe/src/private.rs:ensure_private_dir`.

1. **`crates/plugins/s3/backend-upstream/src/`**:
   - `UpstreamBackend`: wraps `UpstreamBackendConfig`, `noko_plugin_s3_core::UpstreamCredentials` (imported strictly from `noko-plugin-s3-core` because locked `crates/plugins/s3/backend-upstream/Cargo.toml` depends on `core`, `config`, `sigv4`, and `protocol`, not `credfile`, per `PREV-03`), pinned `noko-httpx` client (`RefuseRedirects`, custom CA optional), and `0700` staging directory (`noko-fsafe`).
   - `PutObject` stages payload in a `0600` temp file inside the `0700` staging dir (using drop-guard cleanup so the temp file is removed on both success and error), computes SHA-256 + length, signs request with `noko_plugin_s3_sigv4::sign_upstream_request`, sends over HTTP/TLS, and maps HTTP errors cleanly to `BackendError`.
   - `ListObjectsV2` parses upstream XML using `noko_plugin_s3_protocol::parse_list_objects_v2_xml` enforcing `max_xml_bytes` and rejecting `<!DOCTYPE`/`<!ENTITY`.
2. **`crates/plugins/s3/backend-smb/src/`**:
   - `pub trait Share: Send + Sync`: `capabilities`, `probe`, `stat`, `list`, `read_range`, `write_all`, `delete`, `close`.
   - `SmbBackend`: implements `noko_plugin_s3_core::Backend` over `Arc<dyn Share>`, validating bucket/key confinement via `ObjectKey` (`noko_fsafe::valid_rel`), plus an in-memory `FakeShare` test double and a production `TcpSmbShare` client (fail-closed if unreachable in offline tests).

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Never follow `3xx` redirects on upstream S3 requests (SigV4 credentials must never cross hosts). Always remove the `0600` staging file on error/cancellation via RAII drop guard. Never read ambient `std::env` for proxy or credentials.
- **Required Tests**:
  - Upstream `ListObjectsV2` response containing `<!DOCTYPE` or `<!ENTITY` or exceeding `max_xml_bytes` -> rejected with `BackendError::Internal` / `InvalidArgument`.
  - Upstream `302`/`307` redirect response -> refused fail-closed (`RefuseRedirects`).
  - Upstream `PutObject` success and error -> verifies SigV4 `Authorization` header sent to `wiremock` and asserts `0600` staging file is removed from staging dir after call returns.
  - `SmbBackend` over injected `FakeShare` -> verifies `head_bucket`, `put_object`, `get_object` (with byte range), `list_objects_v2` (prefix/delimiter), `delete_object`, and `close()`.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-s3-backend-upstream -p noko-plugin-s3-backend-smb -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-s3-backend-upstream -p noko-plugin-s3-backend-smb --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-s3-backend-upstream -p noko-plugin-s3-backend-smb --locked` -> exit 0.

- [ ] `UpstreamBackend` and `SmbBackend` (`Share` trait) implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [ ] All XXE rejection, redirect refusal, staging cleanup, and SMB trait tests pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B-CONT` Wave 2.

### Session: 2026-11-29 — implementation
- Implemented upstream request handling and offline security tests, and the SMB Share adapter and fake-share test.
- Production SMB2/3 transport remains absent. Upstream streaming, configurable header bounds, and staging-directory replacement protection remain unresolved. Completion criteria remain open pending corrections and verification.
- Formal reviews and integration are downstream workflow steps.
- Scoped offline fmt and clippy passed; nextest passed 5 tests (0 failures). Complete logs: `tmp/impl-03b-cont-s3-apple/p3b-11c-s3-backends-remote/verify-agent-{fmt,clippy,nextest}-03.log`.

### Session: 2026-12-03 — P11-FIX-S3-SMB
- The existing `Share` adapter now has explicit missing-client failure and fake-share coverage for CRUD, range reads, authentication failure, and path escape rejection.
- No SMB2/3 client is present in workspace dependencies. Production transport remains blocked pending owner approval of client intake; see `target/IMPL-07/evidence/P11-FIX-S3-SMB/findings.md`. The completion criteria remain open.
- Scoped locked offline nextest (15 tests), architecture nextest (28 tests), strict clippy, package formatting, and hakari verify passed; complete logs and exit statuses are in `target/IMPL-07/evidence/P11-FIX-S3-SMB/`.

### Session: 2026-12-03 — SMB review repair
- Passed Samba configuration to the fail-closed production constructor and added a binary `check --config` regression test for its specific diagnostic.
- Scoped offline nextest passed 16 tests and architecture nextest passed 28; strict clippy, package formatting, and hakari verify passed. Logs with exit statuses are under `target/IMPL-07/evidence/P11-FIX-S3-SMB/`.
- Production transport and root-prefix confinement testing remain pending approved SMB client intake.
