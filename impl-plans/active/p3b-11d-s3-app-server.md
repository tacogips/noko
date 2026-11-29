# IMPL-03B-CONT Wave 2: S3 Application Pipeline & Bounded `hyper` HTTP/1.1 Server

**Plan ID**: `p3b-11d-s3-app-server`
**Status**: In Progress
**Parent Plan**: `impl-plans/active/p3b-11-plugin-s3.md`
**Depends On**: `["p3b-11a-s3-domain-security"]`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.4 `IMPL-03B-DR-01`, §5.1, §8 `W4-D21-10`)

---

## 1. Intent, Context, and Non-Goals

Implement the transport-neutral S3 request pipeline (`crates/plugins/s3/app`) and the bounded HTTP/1.1 `hyper`/`hyper-util` TLS/loopback server (`crates/plugins/s3/server`) with structured `CancellationToken` -> stop accept -> drain in-flight `JoinSet` -> close backend handles ordering (`W4-D21-10`).

**Non-Goals**:
- Do NOT pull `axum` (`IMPL-03B-DR-01`).
- Do NOT log bucket names, object keys, principal IDs, or HTTP headers in telemetry output.
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or any crate outside `crates/plugins/s3/{app,server}`.
- Keep every Rust source file strictly under 1,000 lines and inherit workspace `unsafe_code = "forbid"`.

### Write Ownership

- **writePaths**: `crates/plugins/s3/app/src`, `crates/plugins/s3/app/tests`, `crates/plugins/s3/server/src`, `crates/plugins/s3/server/tests`, `impl-plans/active/p3b-11d-s3-app-server.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/foundation/noko-httpx/src/client.rs` (for `hyper`/`tokio-rustls`) and `tokio_util::sync::CancellationToken` + `tokio::task::JoinSet`.

1. **`crates/plugins/s3/app/src/` (`noko-plugin-s3-app`)**:
   - `Application`: holds `Arc<dyn Backend>`, `S3Config`, `InboundCredentialStore`, `AuthorizationPolicy`, `PageTokenCodec`, single-flight readiness probe gate (`tokio::sync::Mutex` / shared state), and serialized JSONL telemetry sink (`TelemetrySink` emitting ONLY timestamp, operation, HTTP status, duration_ms, bytes — zero bucket/key/principal/headers).
   - **Wave 3-callable factory (`PREV-04`)**: pin `pub fn Application::from_config(config: S3Config, backend: Arc<dyn Backend>, inbound_creds: InboundCredentialStore, pagination_keys: PaginationKeyRing, telemetry: TelemetrySink) -> Result<Self, AppError>` that constructs `AuthorizationPolicy` (from `config.authorization`) and `PageTokenCodec` (from `pagination_keys`) internally inside `noko-plugin-s3-app`, because locked `crates/plugins/s3/cli/Cargo.toml` depends on `core`, `config`, `credfile`, `backend-*`, `app`, and `server` (NOT `authz` or `pagetoken`).
   - `Application::handle(&self, req: HttpRequest) -> HttpResponse`: exact pipeline `health (/.well-known/s3-gateway/{live,ready} internal compat paths) -> route -> sigv4 -> authorize -> headers/conditions -> backend service -> XML/body encode`.
   - `Application::close(&self) -> Result<(), BackendError>`: delegates to `backend.close()`.
2. **`crates/plugins/s3/server/src/` (`noko-plugin-s3-server`)**:
   - `S3Server`: binds TCP listener (TLS 1.2+ via `tokio-rustls` or loopback-only `development_plaintext`), enforces `max_header_bytes`, header count cap `max(1, min(1024, max_header_bytes / 2))`, `max_object_bytes` pre-check & streaming cap, `max_chunk_bytes`, `max_in_flight_bytes` semaphore, and `max_concurrent_requests` semaphore.
   - `S3Server::serve(self, cancel: CancellationToken) -> Result<(), ServerError>`:
     1. Accept loop exits immediately when `cancel.cancelled()` fires (stop accept).
     2. Drains all spawned in-flight connection tasks in `JoinSet` until empty.
     3. ONLY AFTER `JoinSet` is completely drained, calls `app.close().await` to close backend handles.

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Never close the backend before every in-flight `JoinSet` request completes (reproduces `TestStopClosesTheBackend` race). Never allow `development_plaintext = true` on non-loopback bind addresses (`0.0.0.0`, non-`127.0.0.1`/`::1`). Never leak bucket, object key, principal, or auth header into telemetry JSONL.
- **Required Tests**:
  - Full `Application::handle` pipeline test: unauthenticated -> 403, unauthorized -> 403, authorized PutObject/GetObject/HeadObject/ListObjectsV2/DeleteObject -> 200/204; telemetry JSONL asserts zero occurrence of bucket name, key, principal, or `Authorization`.
  - Readiness probe single in-flight gate: concurrent ready probes coalesce without launching duplicate backend probes.
  - Bounded limits: oversized header count, oversized `Content-Length` / streaming body `> max_object_bytes`, and concurrency limit enforcement return 413/431/503 cleanly.
  - Shutdown ordering test (`W4-D21-10`): launch an in-flight slow request against `S3Server`, cancel `CancellationToken` while request is active, assert new connections are refused, the in-flight request finishes cleanly, and `backend.close()` is recorded strictly AFTER the in-flight request completes.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-s3-app -p noko-plugin-s3-server -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-s3-app -p noko-plugin-s3-server --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-s3-app -p noko-plugin-s3-server --locked` -> exit 0.

- [ ] `Application` pipeline, JSONL telemetry redaction, and bounded `S3Server` with `JoinSet` graceful drain implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [ ] All pipeline, limit, telemetry-privacy, and shutdown-ordering tests pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B-CONT` Wave 2.

### Session: 2026-11-29 (implementation)
- Implemented the application pipeline, redacted telemetry, bounded HTTP server, and cancellation/drain ordering; added pipeline, privacy, readiness, limit, shutdown, and signed-payload regression tests.
- Completion remains open: the accepted backend interface returns a fully allocated object body, so application/server limits cannot prevent an oversized backend allocation. A bounded read or streaming backend contract requires a cross-plan repair.
- Scoped fmt and clippy passed; locked nextest passed 6 tests. Complete logs: `tmp/impl-03b-cont-s3-apple/p3b-11d-s3-app-server/check-agent-final-{fmt,clippy,nextest}-03.log`. Independent review remains pending.
