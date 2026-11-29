# IMPL-03B Wave 4: Webhooky Official Plugin (`crates/plugins/webhooky`, `bins/noko-webhooky`)

**Plan ID**: `p3b-10-plugin-webhooky`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-web-webhooky.md`
**Depends On**: `p3b-02b-scaffold-web-storage-apple`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.2–§1.4, §4.2, §7.2(3), §8 W4-D21-09); `formal/NokoSpec/Plugins/SocialWebApple/WebhookySecurity.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the Webhooky official plugin (`noko-plugin-webhooky-{core,stream,verify,cli}`) and standalone/plugin binary (`bins/noko-webhooky`), including a safe pure-Rust RFC 6455 WebSocket `/_ws/{fetchUuid}` client over `tokio` + `tokio-rustls` + `ring` + `base64` (`IMPL-03B-DR-01`), verbatim `serde_json::RawValue` JSONL streaming, terminal exit 4 on close code `1008`, and the formally verified inbound HMAC + timestamp skew + verifier-derived replay identity + mandatory cross-invocation atomic SQLite replay store (`NOKO_PLUGIN_STATE_DIR/replay.sqlite3`).

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or pull `tokio-tungstenite` (`IMPL-03B-DR-01`).
- Do NOT couple `crates/plugins/webhooky` to `noko-events` or Layer 5.
- Do NOT allow `--no-replay-check` when `NOKO_PLUGIN_ID` is present.

### Write Ownership

- **writePaths**: `crates/plugins/webhooky/noko-plugin.toml`, `crates/plugins/webhooky/core/src`, `crates/plugins/webhooky/core/tests`, `crates/plugins/webhooky/stream/src`, `crates/plugins/webhooky/stream/tests`, `crates/plugins/webhooky/verify/src`, `crates/plugins/webhooky/verify/tests`, `crates/plugins/webhooky/cli/src`, `crates/plugins/webhooky/cli/tests`, `bins/noko-webhooky/src`, `impl-plans/active/p3b-10-plugin-webhooky.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/foundation/noko-sqlitex/src/lib.rs`, `crates/foundation/noko-flock/src/lib.rs`, and `bins/noko-notion-reader/src/main.rs`.

1. **`core`**:
   - `Config` (`base_url`, `api_key`/`api_secret` in `Zeroizing<String>` with redacted `Debug`/`Display`, `timeout` default 30s, extra headers, `user_agent = "noko-webhooky/<version>"`), `StreamOptions` (`reconnect`, `initial_backoff` 500ms, `max_backoff` 30s, `query_credentials`, `max_records`), `Record { t: i64, fetched: bool, payload: Box<serde_json::value::RawValue> }`, `WebhookyError` + `is_terminal`, `reconnect_backoff(attempt, initial_ms, max_ms) = min(initial_ms * 2^min(attempt.saturating_sub(1), 20), max_ms)`, canonical `dedupe_key(source_id, t, canonical_payload)` via `ring::digest::SHA256`, relay ingestion helper (`fetched && !include_fetched` -> `DroppedFetched`).
2. **`stream`**:
   - Pure safe Rust RFC 6455 client over `tokio::net::TcpStream` + `tokio-rustls` (`webpki-roots` + injectable test TLS config) implementing HTTP/1.1 Upgrade (`Sec-WebSocket-Key` + `ring::digest::SHA1_FOR_LEGACY_USE_ONLY` `Sec-WebSocket-Accept` verification), client-masked frames, fragmented frame reassembly with strict **8 MiB cap**, `Authorization: Bearer <key>:<secret>` header default (extra headers never override `authorization` case-insensitively) or optional query credentials (scrubbed in errors), `ready` frame callback, unknown frame ignoring, Ping/Pong, Close frame status parsing (`1008` -> `ErrStreamClosedByServer` terminal exit 4 even when `reconnect = true`; `1000`/`1001` -> `Ok(())` when `!reconnect` or bounded backoff reconnect when `reconnect = true`), `CancellationToken` clean shutdown.
3. **`verify`**:
   - Fixed per-source `SignatureProfile::{SvixV1, TimestampBodyV1}`:
     - `SvixV1`: requires non-empty ASCII `[A-Za-z0-9_-]+` `delivery_id` (dot-free, whitespace-free); signs `"{delivery_id}.{timestamp}.{raw_body}"`.
     - `TimestampBodyV1`: requires `delivery_id == None`; signs `"{timestamp}.{raw_body}"`.
   - Exact check order (`WebhookySecurity.verify_check_order_and_mac_binding`): (1) `valid_framing` -> `VerifyError::InvalidMessageFraming`, (2) `|now - ts| <= max_skew` (default 300s) -> `VerifyError::TimestampOutOfSkew`, (3) constant-time `("v1", HMAC-SHA256(secret, encoded))` match (`ring::hmac` + `subtle::ConstantTimeEq`) -> `VerifyError::InvalidSignature`. Any failure leaves replay store untouched.
   - Verifier-derived replay identity (`"id:" + delivery_id` for `SvixV1`; `"hash:" + sha256_hex(encoded)` for `TimestampBodyV1`), keyed by trusted `source_id`.
   - Retention validation (`retention_secs >= 2 * max_skew_secs`, default 600s -> else `InvalidRetention`).
   - Shared durable atomic SQLite replay store (`noko-sqlitex` WAL + `BEGIN IMMEDIATE` transaction at `NOKO_PLUGIN_STATE_DIR/replay.sqlite3`): prune ONLY strictly expired rows (`expires_at < now`, keeping `expires_at == now` live!), check duplicate `(source_id, replay_id)` -> `ReplayDetected`, check `live_count >= max_capacity` -> `ReplayCacheSaturated` (exit 5, zero live evictions), insert `(source_id, replay_id, now + retention_secs)` atomically before returning `Ok`. Unavailable/corrupt store -> `ReplayStoreUnavailable` (exit 5).
   - Workflow mode (`NOKO_PLUGIN_ID` present) unconditionally rejects `--no-replay-check` fail-closed.
4. **`cli` + `bins/noko-webhooky`**:
   - Subcommands `stream` (JSONL `{t,fetched,payload}` stdout; exit 0 clean/cancel, 2 usage/config, 4 auth/1008 terminal, 5 transport), `verify`, `dedupe-key`, `--version`, `--help`.

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Never prune `expires_at <= now` — `WebhookySecurity.lean` requires `e.expiresAt >= now` to remain live (prune strictly `expires_at < now`). Never allow caller-supplied replay keys. Use loopback mock RFC 6455 TCP/TLS server in offline `stream` tests.
- **Required Tests** (mapping 1:1 to `WebhookySecurity.lean` + `proptest`):
  - `encode_signed_message` injectivity over valid messages per pinned profile.
  - Check order: invalid framing + stale + bad MAC -> `InvalidMessageFraming`; valid framing + stale + bad MAC -> `TimestampOutOfSkew`; valid framing + in-skew + bad MAC -> `InvalidSignature`; replay store unchanged on all failures.
  - Two separate store handles / invocations sharing one SQLite `replay.sqlite3` with same authenticated delivery -> first inserts, second returns `ReplayDetected` within `[now, now + retention_secs]`.
  - `expires_at == now` remains live after prune; `retention_secs < 2 * max_skew` -> `InvalidRetention`.
  - Full live replay store (`live_count >= max_capacity`) -> `ReplayCacheSaturated` exit 5, all live entries preserved; corrupt/unopenable store -> `ReplayStoreUnavailable` exit 5; `--no-replay-check` with `NOKO_PLUGIN_ID` set -> rejected fail-closed.
  - Mock WebSocket server sending close `1008` with `reconnect = true` -> terminal exit 4; close `1000`/`1001` with `reconnect = false` -> clean exit 0; payload with integer `> 2^53` -> preserved verbatim in `RawValue`; frame > 8 MiB -> rejected.
  - Backoff monotonicity & `<= max_ms` (`proptest`); `fetched == true && !include_fetched` -> dropped.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-webhooky-core -p noko-plugin-webhooky-stream -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-webhooky -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-webhooky-core -p noko-plugin-webhooky-stream -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-webhooky --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-webhooky-core -p noko-plugin-webhooky-stream -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-webhooky --locked` -> exit 0.

- [x] All 4 Webhooky library crates and `bins/noko-webhooky` implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [x] All offline/proptest Lean-invariant tests and verification commands pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 4.

### Session: 2026-11-29 — implementation
- Implemented core, stream, replay verification, CLI and binary, with scoped offline unit, property and loopback TLS tests.
- Final scoped fmt and clippy exited 0; nextest exited 0 with 19 passed. Logs: `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-10-plugin-webhooky/final-check-{fmt,clippy,nextest}-3.log`.
- Formal review and serial integration remain downstream.
