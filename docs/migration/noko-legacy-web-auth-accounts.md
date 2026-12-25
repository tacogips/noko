# Passkey account lifecycle routes and CLI credential revocation

Design against candidate 87cbcbec with the real Hako SQLite and odin-graphql pins. Historical Rust references come from commit a5e62e1a. Wait for an independent Neon review before implementation.

## Scope and public operations

This slice completes seven public operations and keeps their historical names and semantics.

| Operation | Surface | Legacy anchor at a5e62e1a |
| --- | --- | --- |
| `Cli.auth.revoke-key` | `noko auth revoke-key <credential-id>` | `src/commands/security.rs` (`Auth::run`) and `crates/services/noko-server/src/passkeys/storage.rs` |
| `WebApi.web-auth.status` | `GET /api/v1/auth/status` | `crates/services/noko-server/src/passkey_http.rs` (`Endpoint::Status`) |
| `WebApi.web-auth.register-options` | `POST /api/v1/auth/register/options` | `crates/services/noko-server/src/passkey_http.rs` (`Endpoint::RegisterOptions`) |
| `WebApi.web-auth.register-finish` | `POST /api/v1/auth/register/finish` | `crates/services/noko-server/src/passkey_http.rs` (`Endpoint::RegisterFinish`) |
| `WebApi.web-auth.login-options` | `POST /api/v1/auth/login/options` | `crates/services/noko-server/src/passkey_http.rs` (`Endpoint::LoginOptions`) |
| `WebApi.web-auth.login-finish` | `POST /api/v1/auth/login/finish` | `crates/services/noko-server/src/passkey_http.rs` (`Endpoint::LoginFinish`) |
| `WebApi.web-auth.logout` | `POST /api/v1/auth/logout` | `crates/services/noko-server/src/passkey_http.rs` (`Endpoint::Logout`) |

The four device authorization endpoints (`device/start`, `device/info`, `device/poll`, `device/cancel`) and non-null `deviceID` binding in `login/options` remain out of scope. They fail closed with HTTP 503 `{"error":{"code":"service_unavailable","message":"service_unavailable"}}` even when passkey account routes are enabled.

Later work mounted the device endpoints and added sessions for approved devices, which the status route accepts ([administrator approval of a waiting device](noko-device-approve.md)). The `deviceID` binding stays 503.

When `noko serve` starts without explicit auth opt-in flags, all ten `/api/v1/auth/*` routes keep their existing HTTP 503 response and unknown `/api/v1/auth/*` paths keep HTTP 404.

## Known limitations and parity boundaries

* Only supported Odin standard library cryptography is used (`core:crypto`, `core:crypto/sha2`, `core:crypto/ecdsa`, `core:crypto/ed25519`). No custom cryptographic primitives are written.
* Registration and assertion verification support COSE `ES256` (P-256 with SHA-256, algorithm `-7`, ASN.1 DER signature) and `EdDSA` (`Ed25519`, algorithm `-8`, 64-byte signature). Other COSE algorithms such as RSA fail closed with HTTP 401 `unauthorized`.
* Registration accepts `attestationObject` format `"none"` with an empty `attStmt` map. Vendor attestation chains such as `packed` or `apple` are not verified and fail closed with HTTP 401 `unauthorized`.
* Version-2 credential records store an explicit Odin public key object (`credId`, `alg`, `publicKey`) inside `key`. Historical Rust `webauthn-rs` serialized `Passkey` blobs use an incompatible internal schema and fail closed with store unavailable rather than silent fallback.
* Session storage uses Hako SQLite (`sessions.db`) under the private auth root. No Turso or system SQLite library is used.

## Version-2 credential store in authusers and authusers/local

### Pure model updates in `odin/authusers/`

Keep `odin/authusers/*.odin` free of filesystem, clock, entropy, SQLite, and network imports. Preserve the exact import allowlist checked by `verify:auth-users` (`core:slice`, `core:strings`, `core:unicode/utf8`).

Add named policy constants to `odin/authusers/authusers.odin`.

* `MAX_CREDENTIALS :: 32`
* `MAX_CREDENTIAL_ID_BYTES :: 1023`
* `MAX_CREDENTIAL_ID_TEXT :: 1364`
* `MAX_PUBLIC_KEY_BYTES :: 65`
* `Key_Algorithm :: enum i32 { None = 0, Es256 = -7, Ed25519 = -8 }`

Extend `Credential` while keeping its first three fields (`id`, `user`, `revoked`) in place. Because Odin requires positional struct literals to supply every field, update the two existing 3-element positional `Credential` literals in `odin/authusers/authusers_test.odin` and `odin/authusers/replay/main.odin` to named-field literals (`Credential{id = ..., user = ..., revoked = false}`), preserving the exact test count and replay behavior.

```odin
Credential :: struct {
	id:              string,
	user:            Id,
	revoked:         bool,
	alg:             Key_Algorithm,
	public_key:      [MAX_PUBLIC_KEY_BYTES]u8,
	public_key_len:  u8,
	sign_count:      u32,
	backup_eligible: bool,
}
```

Add pure helpers `valid_credential_id(text: string) -> bool` (canonical unpadded base64url of 1 to 1023 bytes, zero spare trailing bits) and `valid_credential_key(c: Credential) -> bool` (`.Es256` with 65-byte uncompressed SEC1 prefix `0x04`, or `.Ed25519` with 32-byte key). Update `valid_state` so each user holds at most `MAX_CREDENTIALS` records and every credential ID is globally unique across all users.

### Durable codec and store in `odin/authusers/local/`

Extend `odin/authusers/local/codec_darwin.odin` to decode, validate, and encode non-empty `credentials` arrays inside each user entry of version-2 `credentials.json`.

Each credential JSON object must contain only the five keys `id`, `key`, `revoked`, `signCount`, and `backupEligible`.

* `id` is a string satisfying `au.valid_credential_id`.
* `key` is a JSON object containing only `credId`, `alg`, and `publicKey`. `credId` must equal `id`. `alg` must be integer `-7` or `-8`. `publicKey` must be canonical unpadded base64url matching the exact byte length for `alg`.
* `revoked` is a boolean.
* `signCount` is a canonical non-negative decimal integer fitting in `u32`.
* `backupEligible` is a boolean.

Malformed entries, unknown keys, duplicate credential IDs, mismatched `credId`, or counts above `MAX_CREDENTIALS` fail closed with `Error.Unavailable`. Existing tests that inject `{"id":"inert"}` continue to fail closed with `Error.Unavailable`.

Extend `odin/authusers/local/store_darwin.odin` so `authlocal` remains the single durable owner of `store.lock` and atomic `credentials.json` publication.

* `revoke_key(service: ^Service, id: string, opts := Options{}, allocator := context.allocator) -> Error` performs a lock-free check, returns `.Missing` for an unknown ID, returns `.None` without writing when already revoked, and otherwise acquires `store.lock`, rereads, flips `revoked = true`, and atomically commits `credentials.json`. Adding `opts` with a default preserves existing callers including `authcli` and the `auth_users` consumer.
* `read_invited_user(service: ^Service, digest: au.Digest, now: i64, allocator := context.allocator)` returns the enabled owner user and existing credential IDs when `digest` is present and `now < expires` and credential count is below `MAX_CREDENTIALS`.
* `enroll_credential(service: ^Service, digest: au.Digest, user_id: au.Id, cred: au.Credential, now: i64, opts := Options{}, allocator := context.allocator) -> Error` locks the store, rereads, verifies the invitation is live for `user_id`, deletes the invitation, verifies `user_id` is enabled, verifies global uniqueness and `MAX_CREDENTIALS`, appends `cred`, and commits atomically.
* `find_active_credential(service: ^Service, cred_id: string, allocator := context.allocator)` returns the enabled user and non-revoked credential record or `.Missing`.
* `commit_sign_count(service: ^Service, user_id: au.Id, cred_id: string, expected_backup_eligible: bool, new_sign_count: u32, opts := Options{}, allocator := context.allocator) -> Error` locks the store, rereads, verifies enabled user and non-revoked credential, checks `backup_eligible` equality and monotonic counter rules, updates `sign_count` if changed, and commits atomically.
* `check_session_subject(service: ^Service, user_id: au.Id, cred_id: string, allocator := context.allocator)` reads `credentials.json` and reports whether `user_id` is enabled and `cred_id` is present and not revoked.

Keep `read_store`, `decode`, `publish`, and `Work` `@(private)` so the negative API probes in `verify:auth-users` continue to pass.

## Pure passkey package `odin/webauth/`

Create `odin/webauth/` with zero filesystem, SQLite, network, clock, or OS entropy calls. Every decision receives `now: i64` and caller-supplied random bytes or IDs. `odin/webauth/` may import `odin/authusers` and Odin standard library packages (`core:crypto/sha2`, `core:crypto/ecdsa`, `core:crypto/ed25519`, `core:crypto/hash`, `core:encoding/base64`, `core:mem`, `core:slice`, `core:strings`, `core:unicode/utf8`). It forbids `odin/webauth/local`, `odin/authusers/local`, `odin/webhost`, `odin/webcli`, `odin/cmd`, and `vendor`.

### Named policy values

```odin
CEREMONY_TTL_SECONDS  :: 300
SESSION_TTL_SECONDS   :: 28800
MAX_PENDING_CEREMONIES :: 256
MAX_SESSIONS          :: 1024
MAX_STARTS_PER_MINUTE :: 60
START_WINDOW_SECONDS  :: 60
TOKEN_BYTES           :: 43
BROWSER_SESSION_COOKIE :: "noko_session"
MAX_AUTHENTICATOR_BYTES :: 64 * 1024
MAX_CLIENT_DATA_BYTES :: 16 * 1024
MAX_SIGNATURE_BYTES   :: 2048
MAX_CBOR_DEPTH        :: 16
```

Expose a `Policy` struct populated by `DEFAULT_POLICY` so tests and callers configure limits through typed values rather than magic literals.

### Pure ceremony and admission decisions

* `admit_start(runtime: ^Runtime, now: i64) -> Error` prunes expired ceremonies (`now >= expires_at`), refuses `.Capacity` when pending count is at least `policy.max_pending` (256), prunes start timestamps with `now - started >= policy.start_window_ns` (60s), refuses `.Capacity` when start count is at least `policy.max_starts_per_minute` (60), and records `now` on admission.
* `begin_registration` and `begin_login` validate uniqueness of `ceremony_id`, guard timestamp addition overflow, and store the pending ceremony with `expires_at = now + policy.ceremony_ttl_ns` (300s).
* `take_ceremony(runtime: ^Runtime, ceremony_id: string, expected_kind: Ceremony_Kind, now: i64) -> (Ceremony, Error)` rejects non-canonical IDs with `.Expired`. When the ID is present, it removes the entry unconditionally (one-use consumption) before returning `.Expired` if `now >= expires_at` or `.Invalid_Request` if the kind differs.
* `session_admit_decision(active_sessions, max_sessions: int) -> Error` refuses `.Capacity` when `active_sessions >= max_sessions` (1024) and never evicts active sessions.
* `subject_admit_decision(user_exists, user_enabled, cred_exists, cred_revoked: bool) -> Error` returns `.None` only when the user exists and is enabled and the credential exists and is not revoked.
* `sign_count_admit(stored, incoming: u32, stored_be, incoming_be: bool) -> bool` requires `stored_be == incoming_be` and either both counters zero or `incoming > stored`.
* `auth_error_status(err: Error)` maps `.Capacity` to 429, `.Expired` to 410, `.Unauthorized` and `.Not_Found` to 401, `.Invalid_Request` to 400, and store or origin failures to 503.

### Pure WebAuthn verification

* Bounded CBOR decoding rejects indefinite-length items, duplicate map keys, recursion deeper than `MAX_CBOR_DEPTH`, and trailing bytes.
* `verify_registration` checks `type == "public-key"`, `id == base64url(rawId)`, `clientDataJSON` (`type == "webauthn.create"`, exact `challenge`, exact `origin`, `crossOrigin != true`, no `topOrigin`), `attestationObject` (`fmt == "none"`, empty `attStmt`, `authData`), `rpIdHash == SHA256(rp_id)`, flags (`UP` and `UV` and `AT` set, `BS` implies `BE`), `attestedCredentialData` credential ID equality with `rawId`, valid `ES256` or `Ed25519` COSE key validated through `core:crypto/ecdsa` or `core:crypto/ed25519`, and zero trailing bytes.
* `verify_assertion` checks `type == "public-key"`, `id == base64url(rawId) == stored.id`, `userHandle == user_id`, `clientDataJSON` (`type == "webauthn.get"`, exact `challenge`, exact `origin`, `crossOrigin != true`, no `topOrigin`), `authenticatorData` (`rpIdHash`, `UP` and `UV` set, `AT` clear, `BS` implies `BE`, zero trailing bytes), cryptographic signature over `authenticatorData || SHA256(clientDataJSON)` via `ecdsa.verify_asn1(..., .SHA256, ...)` or `ed25519.verify`, and `sign_count_admit`.

## Durable local bridge `odin/webauth/local/`

Create `odin/webauth/local/` to compose `odin/webauth`, `odin/authusers/local`, OS entropy (`core:crypto.rand_bytes`), clock (`core:time`), and Hako SQLite (`foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"`).

### Hako SQLite session storage

Store browser sessions in `<auth_root>/sessions.db` inside the owner-checked `0700` auth root directory with file mode `0600`, single-link verification, and `PRAGMA busy_timeout = 5000`.

```sql
CREATE TABLE IF NOT EXISTS web_auth_sessions (
    token_hash BLOB PRIMARY KEY NOT NULL CHECK(length(token_hash) = 32),
    user_id    BLOB NOT NULL CHECK(length(user_id) = 16),
    cred_id    TEXT NOT NULL CHECK(length(cred_id) > 0),
    expires_at INTEGER NOT NULL
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS idx_web_auth_sessions_expires ON web_auth_sessions(expires_at);
CREATE INDEX IF NOT EXISTS idx_web_auth_sessions_user ON web_auth_sessions(user_id);
CREATE INDEX IF NOT EXISTS idx_web_auth_sessions_cred ON web_auth_sessions(cred_id);
```

Store only `SHA-256(token)` in `token_hash`. Wipe plaintext session tokens from stack and heap buffers with `mem.zero_explicit` after rendering `Set-Cookie`.

### Bridge operations

* `status` prunes expired rows (`expires_at <= now`), looks up `SHA-256(cookie_token)` when present and canonical, rechecks durable `credentials.json` via `authlocal.check_session_subject`, deletes the SQLite row if the user was disabled or the credential was revoked, and returns `signed-in` with user name or `signed-out` with null user.
* `register_options` checks `admit_start`, hashes the invitation token, calls `authlocal.read_invited_user`, creates a pending registration ceremony with 32 random challenge bytes and a 43-character ceremony ID, and returns `{ceremonyID, publicKey, excludeCredentials}` with `rp`, `user`, `challenge`, `pubKeyCredParams` (`-7` and `-8`), `timeout` (`300000`), `attestation` (`"none"`), `authenticatorSelection` (`residentKey: "required"`, `requireResidentKey: true`, `userVerification: "required"`), and `excludeCredentials`.
* `register_finish` consumes the ceremony via `take_ceremony`, checks active session count against `MAX_SESSIONS` after pruning expired rows, verifies the registration payload via `wa.verify_registration`, commits the new credential and invitation consumption via `authlocal.enroll_credential`, inserts the new hashed session into `sessions.db` with `expires_at = now + 28800s`, and returns the user name and one-time session token.
* `login_options` refuses non-null `deviceID` with `.Unavailable` (503), checks `admit_start`, creates a pending login ceremony, and returns `{ceremonyID, publicKey}` with `challenge`, `timeout` (`300000`), `rpId`, `allowCredentials` (`[]`), and `userVerification` (`"required"`).
* `login_finish` consumes the ceremony via `take_ceremony`, checks active session count against `MAX_SESSIONS`, resolves the active credential via `authlocal.find_active_credential`, verifies the assertion via `wa.verify_assertion`, commits the updated counter via `authlocal.commit_sign_count`, inserts the hashed session into `sessions.db`, and returns the user name and one-time session token.
* `logout` deletes `SHA-256(cookie_token)` from `sessions.db` when present and canonical and always succeeds with `signed-out`.

## HTTP routing, wire rendering, host integration, and CLI opt-in

### Pure route admission in `odin/localweb/auth_routes.odin`

Keep `odin/localweb/admission.odin` and `odin/localweb/projection.odin` untouched. Add `odin/localweb/auth_routes.odin` with zero sibling package imports, matching all existing files in `odin/localweb/` so `verify:web-bootstrap` mutant replay builds (which copy only `odin/localweb/*.odin`) continue to compile cleanly.

`auth_admit(gate: Gate, configured_origin, method, target: string, headers: []Header, announced: u64, scratch: []u8)` runs only when the host has an active auth service.

1. Enforce the same loopback peer and `Host` check as `admit`.
2. Decode the path once with `decode_path`. If the path is not under `api/v1/auth`, report `is_auth_path = false` so `serve_darwin.odin` falls through to normal `lw.admit`.
3. Classify the path into one of the six account lifecycle routes, one of the four device routes (HTTP 503 `service_unavailable`), or unknown auth route (HTTP 404 `not_found`).
4. Enforce HTTP method (`GET` for `status`, `POST` for the other five, else 405 `method_not_allowed`) and body cap `AUTH_BODY_MAX` (64 KiB, else 413 `body_too_large`).
5. On the five `POST` routes, enforce one `Origin` header matching `configured_origin` verbatim (else 403 `invalid_origin`) and one `Content-Type` header with media type `application/json` (else 415 `json_content_type_required`). Auth `POST` routes do not require `X-Noko-Csrf`, matching legacy `passkey_http.rs`.

Also provide `extract_session_cookie(headers: []Header)` (rejecting missing `=`, duplicate `noko_session` entries, wrong length, or non-base64url characters) and `format_set_cookie(buf: []u8, token, origin: string, clear: bool)` (emitting `noko_session=<token>; Path=/; HttpOnly; SameSite=Strict; Max-Age=<28800|0>` plus `; Secure` for `https://` origins).

### Wire formatting in `odin/webhost/wire.odin`

* Add `case 410: return "Gone"` and `case 429: return "Too Many Requests"` to `status_text`.
* Add optional `set_cookie := ""` parameter to `render_response` and emit `Set-Cookie: <value>\r\n` when non-empty. All auth responses set `no_store = true` (`Cache-Control: no-store`).

### Host adapter in `odin/webhost/auth_darwin.odin` and `serve_darwin.odin`

* Add `Auth_Config :: struct { root, origin: string }` and `Serve_Error.Auth`.
* Add default parameter `auth := Auth_Config{}` to `webhost.serve`.
* When `auth.root != ""`, open `webauth/local.Service` before binding the listener and close it on shutdown. Failure returns `.Auth` before publication.
* In `admit_head`, when `host.auth != nil`, call `lw.auth_admit` before `lw.admit`. Admitted auth routes read their bounded body (up to 64 KiB, strict framing) and dispatch to `auth_handle` in `odin/webhost/auth_darwin.odin`.
* `auth_handle` parses strict JSON request bodies (rejecting unknown fields and invalid types), invokes `webauth/local`, maps errors via `wa.auth_error_status`, renders legacy response JSON (`{"method":"passkey","origin":...,"status":...,"user":...}`, `{"ceremonyID":...,"publicKey":...,"excludeCredentials":...}`, `{"user":...}`, `{"ceremonyID":...,"publicKey":...}`, `{"status":"signed-out"}`) or `{"error":{"code":...,"message":...}}`, attaches `Set-Cookie` on `register/finish`, `login/finish`, and `logout`, and wipes temporary token buffers.

### Explicit opt-in in `odin/webcli/webcli_darwin.odin`

Add `--auth-root ROOT` and `--auth-origin ORIGIN` to `noko serve`.

* Both flags must be provided together. Providing only one is a usage error (exit 2).
* Reject duplicates, relative `--auth-root` paths, invalid origins (via `au.parse_origin`), and use with probe subcommands.
* Omitting both flags leaves `request.auth` empty and preserves the unconfigured 503 behavior.

## Formal verification, replay, and gate plan

### Lean 4 proof in `odin/webauth/proofs/AccountAuth.lean`

Prove the core security invariants without `sorry`, `admit`, `axiom`, `native_decide`, `unsafe`, `implemented_by`, or `extern`.

1. One-use ceremony consumption. After `takeCeremony` succeeds on a ceremony ID, that ID is absent from the remaining pending map and a second `takeCeremony` on the same ID returns `Expired`. Any ceremony with `now >= expiresAt` returns `Expired`.
2. Revoked credential and disabled user denial. `subjectAdmit` accepts only when the user exists, the user is enabled, the credential exists, and the credential is not revoked.
3. Monotonic sign counter and session capacity. `signCountAdmit` rejects any non-increasing counter when either stored or incoming counter is nonzero, and `sessionAdmit` rejects at capacity without evicting active sessions.

### Quint model and replay in `odin/webauth/model.qnt`

Model registration start and finish, login start and finish, ceremony expiry boundary (`now == expiresAt`), one-use ceremony replay rejection, credential revocation, user revocation, session capacity, start rate limiting, and logout. Avoid Quint reserved names (`head`, `next`, `item`) and `val` bindings after effects.

Export deterministic ITF traces for named witnesses and replay them directly through the production `odin/webauth` package in `odin/webauth/replay/`. Include real failure controls (mutants breaking one-use removal, inclusive expiry boundary, and revoked-credential denial) that build cleanly and must diverge on their witness.

### Gate `verify:web-auth-accounts` and existing gate compatibility

`tests/auth_users/gate.py` (`verify:auth-users`) checks exact `@(test)` counts in `odin/authusers` (6), `odin/authusers/local` (7), and `odin/authcli` (4). `odin/localweb/check.py` (`verify:web-bootstrap`) checks exact `@(test)` name lists in `odin/localweb`, `odin/webhost`, and `odin/webcli`.

* Preserve those exact test counts and names in existing packages. Add targeted assertions inside existing tests where appropriate (such as `wire_test.odin` and `store_darwin_test.odin`).
* Place all new `@(test)` suites in `odin/webauth/`, `odin/webauth/local/`, and standalone Odin test packages under `tests/web_auth_accounts/`.

Add `verify:web-auth-accounts` in `mise.toml` (depending on `noko:raven`, `verify:packages`, `build:hako-sqlite`, `build:http-tls`) and include it in `tasks.test.depends`. Its runner `tests/web_auth_accounts/check.py` executes in foreground under `RAVEN_RUN_DIR`.

1. Package boundary checks via `deps.py` for `odin/webauth`, `odin/webauth/local`, `odin/localweb`, `odin/webhost`, `odin/webcli`, and `odin/cmd/noko`.
2. Lean proof verification and hole scan on `odin/webauth/proofs/AccountAuth.lean`.
3. Quint check, named witness export, invariant check, simulation, production replay, and failure-control mutants.
4. Native Odin unit tests in both `-o:none` and `-o:speed` with `-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`.
5. Real compiled debug (`-o:none`) and optimized (`-o:speed`) `noko` binaries tested end-to-end with synthetic local ES256 and Ed25519 authenticators covering unconfigured 503, `noko auth invite`, `GET /api/v1/auth/status` (no cookie, invalid cookie, duplicate cookie, signed-in), registration options and finish, one-use ceremony 410 replay, expired ceremony 410, logout cookie clearing, login options and finish, non-increasing `signCount` 401, `noko auth revoke-key` (missing ID, valid revocation, idempotent repeat with unchanged inode), stale session invalidation after revocation, post-revocation login 401, device route 503, and header validation (403, 405, 415).
