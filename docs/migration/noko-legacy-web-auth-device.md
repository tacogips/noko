# Legacy web auth device authorization flow

Design for migrating the four legacy device authorization HTTP operations to Odin on base `87cbcbec` with Hako SQLite and `odin-graphql`. This document specifies contracts, package boundaries, proofs, and acceptance gates. Implementation and verification follow in later steps.

## Historical anchors and scope

At Rust `a5e62e1a`, `crates/core/noko-surface/src/catalog_rows.rs` defines four `WebApi` operations in the `web-auth` family.

| Operation ID | Method and path | Client mode |
|---|---|---|
| `WebApi.web-auth.device-start` | `POST /api/v1/auth/device/start` | Native |
| `WebApi.web-auth.device-info` | `POST /api/v1/auth/device/info` | Browser |
| `WebApi.web-auth.device-poll` | `POST /api/v1/auth/device/poll` | Native |
| `WebApi.web-auth.device-cancel` | `POST /api/v1/auth/device/cancel` | Native |

Legacy behavior lives in `crates/services/noko-server/src/passkey_http.rs` (`Endpoint::{DeviceStart, DeviceInfo, DevicePoll, DeviceCancel}`, `Endpoint::native`, `Empty`, `DeviceId`, `DeviceSecret`, `BODY_LIMIT`), `crates/services/noko-server/src/passkeys/devices.rs` (`Devices`, `DeviceStart`, `DeviceInfo`, `DevicePoll`, `start_device`, `device_info`, `poll_device`, `cancel_device`, `DEVICE_TTL`, `MAX_DEVICES`), and `crates/services/noko-server/src/passkeys/mod.rs` (`MAX_STARTS_PER_MINUTE`, `admit_start_bucket`, `random_token`, `valid_token`, `hash_token`). Historical integration tests live in `crates/services/noko-server/tests/integration/passkey_http.rs` and `crates/services/noko-server/tests/integration/passkeys.rs`.

Current Odin anchors at `87cbcbec` live in `odin/localweb/admission.odin` (`AUTH_PATHS` admits `/api/v1/auth/device/{start,info,poll,cancel}` with `AUTH_BODY_MAX` of 64 KiB as `Action.Auth_Unavailable`), `odin/localweb/projection.odin` (`reply_for` returns 503 `service_unavailable`), `odin/webhost/serve_darwin.odin`, and `odin/webcli/webcli_darwin.odin`.

Noko uses Hako SQLite (`vendor/hako/.raven/libhako_sqlite.a`) and never uses Turso or system SQLite.

## Policy defaults and cryptography

Keep policy defaults named, typed, and configurable through a `Policy` struct in `odin/webdevice`.

| Policy field | Default value | Meaning |
|---|---|---|
| `ttl_seconds` | `300` | Pending and authorized lifetime in whole seconds |
| `max_pending` | `256` | Active pending plus unconsumed authorized device capacity |
| `max_starts_per_minute` | `60` | Maximum device starts in the trailing 60-second window |
| `rate_window_seconds` | `60` | Sliding rate window in whole seconds |

Fixed token and code constants match the legacy contract.

- Device IDs, device secrets, and issued session tokens are 32 random bytes encoded as 43-character URL-safe unpadded base64 (`TOKEN_BYTES = 32`, `TOKEN_LEN = 43`).
- User confirmation codes are 8 uppercase ASCII characters derived from the first 8 characters of a fresh base64url token (`CODE_LEN = 8`).
- Random bytes come only from `/dev/urandom` with a full-read loop guarding `EINTR`, zero progress, and short reads, and raw random buffers are wiped with `mem.zero_explicit`.
- Secret digests use `core:crypto/sha2` (SHA-256, 32 bytes). Secret comparisons use `core:crypto.compare_constant_time`. Plaintext device secrets are never persisted.
- No custom cryptographic primitives are introduced.

## Wire contract and HTTP admission

Every device authorization response uses `Content-Type: application/json`, `Cache-Control: no-store`, existing `webhost` hardening headers, and deterministic sorted JSON object keys.

Error responses use the legacy auth envelope `{"error":{"code":"<code>","message":"<code>"}}`.

| Condition | HTTP status | Error code |
|---|---|---|
| Device auth unmounted or store error or clock rollback | `503` | `service_unavailable` |
| Wrong HTTP method on a matched device route | `405` | `method_not_allowed` |
| Body exceeds `AUTH_BODY_MAX` (64 KiB) | `413` | `body_too_large` |
| Missing or non-JSON `Content-Type` | `415` | `json_content_type_required` |
| Browser `Origin` present on native route or missing/mismatched on `device/info` | `403` | `invalid_origin` |
| Invalid or missing browser CSRF on `device/info` | `403` | `invalid_csrf` |
| Malformed JSON, unknown field, duplicate key, wrong type, or trailing bytes | `400` | `invalid_request` |
| Pending capacity (256) or start rate bucket (60 per 60s) reached | `429` | `capacity` |
| Unknown device, wrong or malformed secret, expired, cancelled, already consumed, or info after approval | `410` | `expired` |
| Authorized user or credential revoked before poll | `401` | `unauthorized` |

Request and success payload schemas match `passkey_http.rs`.

- `POST /api/v1/auth/device/start` takes `{}` and returns 200 `{"code":"<8-char>","deviceID":"<43-char>","deviceSecret":"<43-char>","verificationURL":"<origin>/#/auth/device/<deviceID>"}`.
- `POST /api/v1/auth/device/info` takes `{"deviceID":"<id>"}` and returns 200 `{"code":"<8-char>","origin":"<origin>"}` only while the device is unexpired and still pending.
- `POST /api/v1/auth/device/poll` takes `{"deviceID":"<id>","deviceSecret":"<secret>"}`. While pending it returns 200 `{"status":"pending"}`. When authorized it atomically consumes the one-use exchange and returns 200 `{"status":"authorized","token":"<43-char>","user":"<name>"}`.
- `POST /api/v1/auth/device/cancel` takes `{"deviceID":"<id>","deviceSecret":"<secret>"}` and returns 200 `{"status":"cancelled"}`.

Admission preserves `odin/localweb/admission.odin` unchanged. `localweb.admit` continues to admit `/api/v1/auth/device/{start,info,poll,cancel}` as `Action.Auth_Unavailable` with `AUTH_BODY_MAX` (64 KiB) and requires browser CSRF only when browser headers (`Origin`, `X-Noko-CSRF`, `X-Riela-CSRF`, `X-Noko-Profile`, `X-Riela-Profile`) are present.

When device auth is unmounted, `webhost` falls through to `localweb.reply_for(.Auth_Unavailable, ...)` and returns fail-closed 503 `service_unavailable`.

When device auth is mounted, `odin/localweb/device_routes.odin` specializes `Action.Auth_Unavailable` before `100 Continue` and body retention.

1. Match exact raw target without query strings, percent-encoding aliases, or trailing slashes against the four device paths. Unmatched auth paths keep their existing 503 behavior.
2. Require exact method `POST`. Return 405 `method_not_allowed` otherwise.
3. Enforce `Endpoint::native` semantics. Native routes (`start`, `poll`, `cancel`) require no `Origin` header and no browser CSRF header. If `Origin` is present on a native route, return 403 `invalid_origin` without mutating state. Browser route `info` requires `Origin` matching the host authority (`http://127.0.0.1:<port>` or `http://localhost:<port>` matching `Host` and the configured origin), and `localweb.admit` already validates live CSRF whenever `Origin` is present.
4. Require `Content-Type` equal to `application/json` (allowing parameters via `json_media`). Return 415 `json_content_type_required` otherwise.
5. Retain body bytes strictly up to `AUTH_BODY_MAX` through fixed and chunked framing, rejecting surplus bytes beyond the frame with 400 `invalid_request`.
6. Parse JSON strictly in `odin/localweb/device_routes.odin` before calling the store. Reject invalid UTF-8, duplicate keys after escape decoding, unknown fields, non-string values, missing required fields, and trailing tokens with 400 `invalid_request`.

## Package boundaries and architecture

Keep changes strictly within the allowed files and preserve every dependency rule checked by `verify:web-bootstrap`.

### Pure domain package `odin/webdevice/`

`odin/webdevice` has zero imports of `webhost`, `webcli`, `localweb`, `vendor`, filesystem, SQLite, or sockets. It owns the `Policy` struct, `Status` enum (`Pending`, `Authorized`, `Consumed`, `Cancelled`), `Error` enum (`None`, `Capacity`, `Expired`, `Unauthorized`, `Invalid_Request`, `Store_Unavailable`), token validation (`valid_token`), SHA-256 digesting and constant-time check (`hash_secret`, `secret_matches`), verification URL formatting, and pure state-machine transitions (`start`, `info`, `approve`, `poll`, `cancel`, `revoke`) over an explicit bounded table with an explicit `last_now` monotonic clock guard.

State transition invariants enforced in `odin/webdevice`

- Expiry boundary is strict (`now < expires_at` is live, `now >= expires_at` is expired).
- Monotonic clock guard rejects any operation where `now < last_now` with `Store_Unavailable` without mutating state.
- `start` prunes active entries with `now >= expires_at`, checks active count `< policy.max_pending`, prunes start timestamps with `now - started >= policy.rate_window_seconds`, checks window count `< policy.max_starts_per_minute`, records the new start timestamp, and inserts a `Pending` device with `expires_at = now + policy.ttl_seconds`.
- `info` succeeds only when the device exists, `now < expires_at`, and `status == .Pending`. Any other state returns `Expired`.
- `approve` (the narrow approval seam) succeeds only when the device exists, `now < expires_at`, `status == .Pending`, and `user_name` is non-empty and valid. It transitions `status` to `.Authorized` and records `user_name` without issuing a session token yet.
- `poll` validates `valid_token(secret)`, compares `hash_secret(secret)` against the stored digest in constant time, and checks `now < expires_at`. Failure or `.Cancelled` or `.Consumed` returns `Expired` without mutating state. If `.Pending`, it returns `Pending`. If `.Authorized`, it transitions `status` to `.Consumed` atomically and returns `Authorized` (or, if marked revoked, transitions to `.Consumed` and returns `Unauthorized`).
- `cancel` validates `valid_token(secret)`, compares `hash_secret(secret)` in constant time, and checks `now < expires_at` and `status` in `{.Pending, .Authorized}`. On match it transitions `status` to `.Cancelled`. Any mismatch, expiry, or terminal state returns `Expired` without mutating state.

### Durable SQLite adapter `odin/webdevice/local/`

`odin/webdevice/local` imports `odin/webdevice` and links `../../../vendor/hako/.raven/libhako_sqlite.a` directly using the same defensive SQLite conventions as `odin/records/owner/sqlite_darwin.odin` (`SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION = 0`, `SQLITE_DBCONFIG_DEFENSIVE = 1`, `SQLITE_LIMIT_LENGTH`, parameterized statements finalized on every path, and `BEGIN IMMEDIATE` transactions with `busy_timeout`). It never imports `webhost`, `webcli`, `cmd`, or system SQLite.

Admission and waiting (both enforced by the store, tested in `store_darwin_test.odin`):

- The root is opened without following a link, and the database is admitted by `odin/sqlitefile`, so an existing database is never opened by a second descriptor that would drop this process's SQLite locks. SQLite then opens it with no-follow, and before any SQL the descriptor it holds must be the admitted file. A device root reached through a symbolic link is refused.
- The server's store never sleeps on another writer: a contended start, poll or cancel answers 503 at once, so one busy database cannot stall the listener. `noko auth` still waits up to two seconds, and a decided change still waits at commit.

Database schema in `<root>/device_auth.sqlite`

- `device_meta(id INTEGER PRIMARY KEY CHECK (id = 1), origin TEXT NOT NULL, last_now_sec INTEGER NOT NULL)` pins the configured origin and the monotonic clock watermark. Reopening with a different origin or observing `now < last_now_sec` fails closed with `Store_Unavailable`.
- `devices(device_id TEXT PRIMARY KEY, secret_sha256 BLOB NOT NULL, code TEXT NOT NULL, created_at_sec INTEGER NOT NULL, expires_at_sec INTEGER NOT NULL, status INTEGER NOT NULL, user_name TEXT, revoked INTEGER NOT NULL DEFAULT 0)` stores durable `Pending`, `Authorized`, `Cancelled`, and `Consumed` records. Plaintext secrets and session tokens are never stored.
- `device_starts(id INTEGER PRIMARY KEY AUTOINCREMENT, started_at_sec INTEGER NOT NULL)` tracks the 60-second start rate bucket durably.

Active capacity queries count only rows with `status IN (Pending, Authorized) AND expires_at_sec > now`. Terminal `Cancelled` and `Consumed` rows remain durable for audit and replay prevention without consuming active capacity.

The indexes `devices_by_status(status, expires_at_sec)` and the partial `devices_used(created_at_sec DESC, device_id)` over unrevoked used rows with a name are the only ones. A start and `noko auth devices` name them, so ended rows are not visited. A store made without them gains both in one transaction on open or attach. Both first require the pin: one metadata row whose origin is TEXT of 1 to 256 bytes, which open also compares with its own origin. A missing or damaged pin refuses the store unchanged. Any other object, another definition or only one of the two refuses the store. The stored version stays 1.

The narrow approval seam exports `approve_device(store, device_id, user_name, now)` (and optional `revoke_device(store, device_id, now)` for revocation tests) so local fixtures and future `accounts48` login ceremonies can authorize a pending device without any HTTP approval shortcut in product code.

### Route adapter `odin/localweb/device_routes.odin`

`odin/localweb/device_routes.odin` stays inside `odin/localweb` with zero new package imports so `odin/localweb` remains free of `webhost`, `webcli`, `webconfig`, `localconfig`, `cmd`, and `vendor`. It defines `Device_Route` (`None`, `Start`, `Info`, `Poll`, `Cancel`), `device_route(target)`, `device_admit(gate, method, route, headers, configured_origin)`, and strict JSON request parsers for `Start`, `Info`, `Poll`, and `Cancel`.

### Host and CLI wiring `odin/webhost/device_darwin.odin`, `serve_darwin.odin`, `webcli_darwin.odin`

- `odin/webcli/webcli_darwin.odin` reads `NOKO_DEVICE_AUTH_ROOT` at `noko serve` startup. When absent, device auth stays unmounted (fail-closed 503) and existing CLI syntax and help text stay unchanged. When present, the value must pass `ins.path_ok` as an absolute directory path, or startup fails before binding the listener.
- `odin/webhost/device_darwin.odin` owns the `Device_Host` handle, opens `<root>/device_auth.sqlite` via `odin/webdevice/local` after the listener binds its concrete port (pinning origin `http://127.0.0.1:<port>`), handles framed device requests, wipes temporary secret and token buffers with `mem.zero_explicit`, and closes the SQLite handle cleanly on every shutdown path before unpublishing state.
- `odin/webhost/serve_darwin.odin` adds `device_route` to `Connection` and `device` to `Host`, hooks `Action.Auth_Unavailable` specialization in `admit_head`, retains body bytes in `consume_body`, dispatches in `dispatch`, and tears down `host.device` in `serve`.

## Implementation guardrails

- In Odin, `foreign` and `distinct` are reserved words and must never name variables or fields.
- In Odin, `len` of a fixed array is an unsigned integer. Check signed indices against bounds before conversion, keep lengths and offsets the same type, and guard zero progress and short I/O on every read and write.
- In Quint, `head` and `next` are builtins and must not be shadowed. Avoid `item` as a variable or parameter name and avoid `val` bindings after effects.
- `odin/localweb/check.py` (run by `verify:web-bootstrap`) enforces an exact `@(test)` name allowlist on `*_test.odin` files in `odin/localweb`, `odin/webhost`, and `odin/webcli`, and `odin/localweb/check.py` is outside our allowed edit scope. Place all new `@(test)` procedures in `odin/webdevice/`, `odin/webdevice/local/`, and `tests/web_auth_device/` so `verify:web-bootstrap` stays intact.

## Formal verification and acceptance plan

### Lean proof `odin/webdevice/proofs/DeviceAuth.lean`

Prove warning-free without `sorry`, `admit`, `axiom`, `native_decide`, `unsafe`, `implemented_by`, or `extern`.

1. One-use poll consumption. If an authorized device is polled with its bound secret while unexpired, it transitions to `Consumed`, and any subsequent poll on a `Consumed` device fails with `Expired`.
2. Expiry and cancel dominance. Once `now >= expires_at`, or once `status` is `Cancelled` or `Consumed`, none of `info`, `approve`, `poll`, or `cancel` can succeed or transition back to `Pending` or `Authorized`.
3. Secret binding. Neither `poll` nor `cancel` can succeed when the presented secret digest differs from the stored digest, and a failed check leaves the device record unchanged.
4. Capacity and rate bounds. Checked start admission succeeds only when active pending count is strictly below `max_pending` and window start count is strictly below `max_starts_per_minute`, preserving both upper bounds.

### Quint model and production replay `odin/webdevice/model.qnt`

Model a bounded finite domain (for example 2 devices, 2 secrets, 2 users, capacity limit 2, rate limit 2, TTL 3, monotonic clock) avoiding `head`, `next`, `item`, and `val` after effects. Record every operation and input in post-state and check state invariants (one-use consumption, expiry dominance, cancel dominance, secret binding, capacity bound, monotonic clock).

Export deterministic ITF witnesses covering full lifecycle, wrong-secret rejection on poll and cancel, double-poll rejection, post-cancel poll rejection, expiry at exact `now == expires_at`, info rejection after approval, monotonic clock rollback refusal, and capacity exhaustion. Replay every witness through the public production transition in `odin/webdevice` from a replay harness under `tests/web_auth_device/`, comparing every output and state field. Include targeted failure controls (mutants that break constant-time/digest check, skip one-use consumption on poll, or use `now <= expires_at`) and confirm each mutant diverges at the expected witness step.

### Native tests and loopback HTTP acceptance `tests/web_auth_device/`

- Package dependency checks via `.agents/skills/odin-package-design/scripts/deps.py` confirming `odin/webdevice` has no `vendor`, `webhost`, or `webcli` imports, `odin/localweb` keeps its exact forbidden set, and `odin/webdevice/local` links only `vendor/hako/.raven/libhako_sqlite.a` (no system SQLite).
- External consumer build and private-access negative probe under `tests/web_auth_device/`.
- Counted native tests in `odin/webdevice`, `odin/webdevice/local`, and `tests/web_auth_device` in both `-debug` and `-o:speed` modes with `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and `-define:ODIN_TEST_THREADS=1`, covering 256 pending capacity, 60/min sliding rate bucket, 300s exact TTL boundary, Hako SQLite durability across reopen, monotonic clock rollback refusal, narrow approval seam, revocation 401 followed by 410, and zero plaintext secret in database file bytes.
- Real loopback HTTP acceptance in `tests/web_auth_device/check.py` driving both `-debug` and `-o:speed` builds of `noko serve --port 0` under isolated scratch directories (`RAVEN_RUN_DIR` / `scripts/odin_paths.py`). Cover unmounted fail-closed 503 on all four paths, mounted `start` / `info` / `poll` (pending) / wrong-secret 410 / browser-`Origin`-on-native 403 / missing-`Origin`-on-`info` 403 / bad-method 405 / bad-media-type 415 / invalid-JSON-unknown-field 400 / oversize-body 413, narrow-seam SQLite approval followed by `info` 410, first `poll` 200 authorized with 43-char token and user, double-poll 410, `cancel` with wrong secret 410 and right secret 200 followed by post-cancel `poll` 410 and `info` 410, and 61st `start` capacity 429.

### Mise integration

Add focused task `verify:web-auth-device` to `mise.toml` (depending on `noko:raven`, `verify:packages`, `build:hako-sqlite`, `build:http-tls`, running `tests/web_auth_device/gate.py` through `.raven/raven builds run`) and add `verify:web-auth-device` once to `[tasks.test]` `depends`. Preserve all existing tasks and gates.

## Limitations and open parity items

- WebAuthn passkey ceremonies (`/api/v1/auth/login/options`, `/api/v1/auth/login/finish`, `/api/v1/auth/register/options`, `/api/v1/auth/register/finish`), `/api/v1/auth/status`, and `/api/v1/auth/logout` are not mounted in this task and remain fail-closed 503 `service_unavailable`.
- An administrator approves, refuses and revokes devices with `noko auth` ([administrator approval of a waiting device](noko-device-approve.md)). Approval by the user's own passkey in the browser (`login/options` with a `deviceID`) is still open and stays 503.
- With passkey accounts mounted, the token returned by `device/poll` is recorded as an 8 hour passkey session that `GET /api/v1/auth/status` accepts ([details](noko-device-approve.md)). Without accounts no session store exists and no route accepts the token. Routes other than status and logout do not read a session.
- Lean proves the pure transition invariants and Quint checks the finite state space. Neither proves SQLite C library internals or OS kernel socket scheduling, which are covered by native and loopback acceptance tests.
