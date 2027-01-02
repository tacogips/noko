# Loopback web settings for scoped API keys and server-open control

Design for `87cbcbec` with the real Hako SQLite and `odin-graphql` pins. Noko uses SQLite and never Turso. The checks below define the acceptance criteria. `mise run verify:web-settings` runs the new suite. This document records no execution results.

## Evidence and wire contract

At Rust `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, `crates/core/noko-surface/src/catalog_rows.rs` defines five `WebApi` operations under `web-settings` alongside the four worker routes. The paired fixtures under `testdata/parity/{features/web,expected}/feat-surface-web-settings-*` compare step 2 against pinned Riela.

| WebApi.web-settings operation | Request | Pinned Riela response |
| --- | --- | --- |
| `api-keys-read` (`7ae948cb`) | `GET /api/v1/settings/api-keys` | `404` `{"error":{"code":"not_found","message":"Unknown API route"},"revision":2}` |
| `api-keys-issue` (`f6f3628b`) | `POST /api/v1/settings/api-keys` | `403` `{"error":"invalid_csrf"}` |
| `api-keys-policy` (`ea06da41`) | `PUT /api/v1/settings/api-keys` | `403` `{"error":"invalid_csrf"}` |
| `api-keys-revoke` (`fdddca00`) | `DELETE /api/v1/settings/api-keys` | `403` `{"error":"invalid_csrf"}` |
| `server-open` (`f0de977a`) | `POST /api/v1/settings/server/open` | `403` `{"error":"invalid_csrf"}` |

All four mutating probes sent JSON `{}` with a matching `Origin` header and no CSRF header. `crates/services/noko-server/src/api_keys/mod.rs` (`ApiKeyStore`, `IssuedApiKey`, `ApiKeyError`) and `model.rs` (`ApiKeyIssue`, `ApiKeyRecord`, `GrantActivation`, `KeyPurpose`, `State.require_client_key`) hold persistent scoped key storage with `require_client_key` defaulting to `true`, scopes `read`, `operate`, and `admin`, SHA-256 token digests, one-time plaintext token issuance using the `noko_` prefix plus 43 URL-safe base64 characters while rejecting `noko_plg_`, trimmed non-empty names up to 200 bytes without control characters, and revocation dominance in `effective_activation`.

`design-docs/specs/design-gpui-desktop.md` specifies `POST /api/v1/settings/server/open` as a loopback host route. `testdata/audit/traceability/web-desktop.toml` records that loopback API-key HTTP routes were excluded in Rust under D25 (`superseded_d25`) and `POST /api/v1/settings/server/open` was deferred to phase 8 (`deferred_phase8`).

In the current Odin codebase, `odin/localweb/admission.odin` classifies `/api/v1/settings/*` as `Unknown_Api`. `odin/localweb/workers.odin` and `odin/webhost/workers_darwin.odin` handle only `/api/v1/settings/workers*`. `odin/webhost/serve_darwin.odin` and `odin/webcli/webcli_darwin.odin` have no mount for `api-keys` or `server/open`. `odin/servicekeys/servicekeys.odin` and `odin/servicekeys/local/sqlite_darwin.odin` provide the owner-only Hako SQLite grant store pattern.

Preserve all five pinned responses by default when settings routes are unmounted, including `404` for valid-CSRF requests when unmounted. The local opt-in extension below defines the mounted behavior while preserving `localweb.admit`, `bootstrap_darwin.odin`, worker settings, and all unrelated routes.

## Admission, opt-in, and ownership

* Leave `noko serve` CLI syntax and help text unchanged. At `serve` startup only, `odin/webcli/webcli_darwin.odin` reads `NOKO_SETTINGS_PROFILE` and optional `NOKO_SETTINGS_WRITE_PROFILE`. When `NOKO_SETTINGS_PROFILE` is absent, settings routes stay unmounted and `NOKO_SETTINGS_WRITE_PROFILE` must also be absent or startup fails with exit code 2. When present, `NOKO_SETTINGS_PROFILE` must equal the validated selected profile or startup fails with exit code 2. When `NOKO_SETTINGS_WRITE_PROFILE` is present, it must equal the enabled profile or startup fails with exit code 2. Absence of `NOKO_SETTINGS_WRITE_PROFILE` mounts read-only service where `GET /api/v1/settings/api-keys` is served and mutations return `403`.
* `odin/webhost/serve_darwin.odin` accepts a `Settings` option defaulting to disabled so all existing callers stay intact. When enabled, `serve` requires exclusive profile control ownership via `control_open` even without a configured instance store, and opens or initializes the profile's private Hako SQLite settings store before publishing readiness. Startup failures return a dedicated `Serve_Error.Settings` mapped to exit code 1 with a fixed diagnostic that never echoes paths or tokens.
* Keep the numeric loopback listener, `parse_head`, `localweb.admit`, and existing rejection order intact. Do not edit `odin/localweb/admission.odin` or `odin/webhost/bootstrap_darwin.odin`.
* Add `odin/localweb/settings.odin` in `package localweb`, reusing package-private header and secret helpers. Only specialize `Unknown_Api` after `admit` by exact raw method and target. Queries, percent-encoding aliases, extra separators, suffixes, and wrong verbs never match and fall through to `404`.
  * `GET /api/v1/settings/api-keys` maps to `.Api_Keys_Read`
  * `POST /api/v1/settings/api-keys` maps to `.Api_Keys_Issue`
  * `PUT /api/v1/settings/api-keys` maps to `.Api_Keys_Policy`
  * `DELETE /api/v1/settings/api-keys` maps to `.Api_Keys_Revoke`
  * `POST /api/v1/settings/server/open` maps to `.Server_Open`
* For every enabled route, `settings_authorized` rejects `X-Riela-Profile`, `X-Riela-CSRF`, `Authorization`, and `Cookie`. It requires exactly one `X-Noko-Profile` matching the served profile, a matching same-authority HTTP `Origin`, and exactly one live `X-Noko-CSRF` verified in constant time even for `GET`. Mutations additionally require the startup write grant, exactly one `X-Noko-Settings-Write` equal to `1`, and `Content-Type` matching `application/json`.
* Missing or mismatched `X-Noko-CSRF` returns `403` `{"error":"invalid_csrf"}` so both browser and non-browser probes fail closed with the pinned CSRF refusal. Other authority failures return `403` `{"error":"settings_forbidden"}` without touching the store. Settle authority and body cap before `100 Continue`. Never log or echo inputs or tokens.
* Bound retained body bytes for settings routes to `SETTINGS_BODY_MAX` (4096 decoded bytes) through fixed and chunked framing, returning `413` `{"error":"body_too_large"}` on overflow. Dispatch once after complete framing. Every reply sets `Cache-Control` to `no-store`.
* Before touching storage on any settings request, `odin/webhost/settings_darwin.odin` verifies live control ownership via `control_authority`. Loss of ownership returns `403` `{"error":"settings_forbidden"}`.

## Pure domain model and HTTP schemas

Create pure `odin/websettings/` (`package websettings`) with zero imports of `webhost`, `webcli`, `localweb`, `vendor`, SQLite, OS APIs, filesystem, clock, entropy, or providers. Every transition borrows inputs and returns bounded values. Never use Odin reserved words `foreign` or `distinct` as variable names. Check signed indices against bounds before conversion and keep lengths and offsets the same type.

### Domain types and bounds

* `MAX_KEYS :: 64`
* `NAME_MAX :: 200`
* `ID_MAX :: 64`
* `DIGEST_BYTES :: 32`
* `TOKEN_PREFIX :: "noko_"`
* `PLUGIN_PREFIX :: "noko_plg_"`
* `TOKEN_PAYLOAD_LEN :: 43`
* `TOKEN_LEN :: 48`
* `Purpose` enum `Client`, `Worker`
* `Scope` enum `Read`, `Operate`, `Admin`
* `Activation` enum `Provisional`, `Active`, `Revoked`
* `Record` holds metadata only (`id`, `name`, `purpose`, `worker_id`, `scope`, `created_at`, `has_expires`, `expires_at`, `has_revoked`, `revoked_at`, `activation`). It contains no plaintext token and no digest.
* `Stored_Key` holds `record` and `digest` (`[32]u8`). Plaintext tokens never appear in `Stored_Key` or `State`.
* `State` holds `require_client_key` (default `true`), `revision`, `count`, and bounded `keys` storage up to `MAX_KEYS`.

### Pure transitions and JSON contracts

1. `GET /api/v1/settings/api-keys` (`decide_read`) requires an empty body (`400` `{"error":"invalid_settings_request"}` if non-empty). Returns `200` with `{"requireClientKey":<bool>,"revision":<u64>,"keys":[...]}`. Each key entry includes `id`, `name`, `purpose`, `workerID` (string or `null`), `scope`, `createdAt`, `expiresAt` (unix seconds or `null`), `revokedAt` (unix seconds or `null`), and `activation` (`effective_activation`). Neither `token` nor `digest` is ever serialized.
2. `POST /api/v1/settings/api-keys` (`decide_issue`) accepts strict JSON `{"name":"...","scope":"read|operate|admin","expiresAt":<optional positive i64 or null>}`. Reject unknown fields, duplicate keys, wrong types, non-UTF-8 bytes, trailing values, empty or untrimmed names, names over 200 bytes, control characters, or `expiresAt <= now` with `400` `{"error":"invalid_settings_request"}`. Reject when `count >= MAX_KEYS` with `409` `{"error":"settings_capacity"}` without mutating state. On success, append a `Client` key (`workerID` absent) with `activation` set to `Active`, `revokedAt` absent, and only the SHA-256 `digest` stored. Increment `revision` and return `201` with `{"key":<Record>,"token":"noko_<43 urlsafe base64>","revision":<u64>}`. The plaintext token is returned once and wiped from memory after rendering.
3. `PUT /api/v1/settings/api-keys` (`decide_policy`) accepts strict JSON `{"requireClientKey":<bool>}`. Reject invalid shapes with `400` `{"error":"invalid_settings_request"}`. Atomically update `require_client_key`, bump `revision` on change, and return `200` with `{"requireClientKey":<bool>,"revision":<u64>}`.
4. `DELETE /api/v1/settings/api-keys` (`decide_revoke`) accepts strict JSON `{"id":"..."}` with a valid identifier. Reject invalid payloads with `400` `{"error":"invalid_settings_request"}`. If `id` is absent, return `404` `{"error":"not_found"}` without mutating state. If `id` exists and is not yet revoked, set `revoked_at` to `now`, set `activation` to `Revoked`, increment `revision`, and return `200` with `{"key":<Record>,"revision":<u64>}`. If `id` is already revoked, preserve its original `revoked_at` and `Revoked` activation without mutating state and return `200` with the unchanged `key` and `revision`.
5. `POST /api/v1/settings/server/open` (`project_server_open`) accepts an empty JSON object `{}` (rejecting any other payload with `400` `{"error":"invalid_settings_request"}`). Returns `200` with `{"enabled":true,"url":"http://127.0.0.1:<port>"}` derived purely from the verified bound loopback port and host enabled state. It never launches a browser, spawns an external app, runs an OS script, or changes OS settings.

### Core invariants

* Revocation is monotonic. Once a key has `revoked_at` set or `activation == .Revoked`, `effective_activation` is permanently `.Revoked`, `revoked_at` is never cleared or overwritten, and no transition can restore it to `.Active` or `.Provisional`.
* Plaintext secrets are never persisted. Persistent state stores only `Record` metadata and 32-byte SHA-256 `digest` values.
* Key count never exceeds `MAX_KEYS`, and every refusal (`400`, `403`, `404`, `409`, `413`, `503`) leaves durable state unchanged.

## Hako SQLite persistence adapter

Create `odin/websettings/local/` (`package websettings_local`) following `odin/servicekeys/local/sqlite_darwin.odin` and `store_darwin.odin`.

* Link only against `../../../vendor/hako/.raven/libhako_sqlite.a` built by `build:hako-sqlite`. Never link system SQLite and never use Turso.
* Store the profile database in `~/.noko/web-settings/<profile>/settings.db`, beside the inventory scope so the overview scan never counts it (`0700` directory, owner EUID verified, `O_NOFOLLOW`, no symlinks, single-link `0600` database and journal files).
* Acquire an owner-only `flock` lock before every read or write transaction and re-verify file identity (device, inode, owner, mode) after locking. Fail closed with `503` `{"error":"settings_unavailable"}` on lock contention, permission/ownership failure, symlink, or corrupt database.
* Use `STRICT` SQLite tables with `PRAGMA application_id`, `PRAGMA user_version = 1`, `PRAGMA journal_mode = DELETE`, and `BEGIN IMMEDIATE` transactions that roll back on any error.
  * `settings_policy` singleton row storing `version`, `require_client_key` (default `1`), and `revision`
  * `api_keys` storing `id` (primary key), `name`, `purpose`, `worker_id`, `scope`, `created_at`, `expires_at`, `revoked_at`, `activation`, and `digest` (`BLOB NOT NULL UNIQUE CHECK(length(digest) = 32)`)
* Generate 32 random bytes from `/dev/urandom` (`O_NOFOLLOW`, `O_CLOEXEC`, guarding `EINTR` and short reads) for token generation, encode as 43 URL-safe base64 characters without padding, prefix with `noko_`, and retry up to 8 times if the payload starts with `plg_` so ordinary keys never cross the plugin namespace. Generate random hex key IDs from `/dev/urandom`.
* Compute the 32-byte SHA-256 digest using Odin's standard library `core:crypto/sha2` before calling `websettings.decide_issue` and executing the SQLite `INSERT`. Zero the temporary random bytes and plaintext token buffers with `mem.zero_explicit` before returning.
* Provide explicit fault injection hooks (`Fault` enum defaulting to `.None`) so native tests can deterministically exercise lock failure, entropy failure, and corrupt storage without altering production behavior.

## Formal verification and acceptance plan

* In `odin/websettings/proofs/Bound.lean`, prove revocation monotonicity (once revoked, `effectiveActivation` stays `Revoked` and `revokedAt` stays set across all transitions) and secret non-persistence plus bounded capacity (persistent records carry digests only, issuance succeeds only when `count < MAX_KEYS` yielding `count + 1 <= MAX_KEYS`, and read projections expose metadata only). Verify warning-free with no `sorry`, admits, or custom axioms.
* In `odin/websettings/model.qnt`, build an independent finite Quint model covering `init`, `read`, `issue`, `policy`, `revoke`, `serverOpen`, capacity exhaustion, lock failure, unknown-key revocation, repeat revocation, and write-grant denial. Avoid Quint builtins and reserved names (`head`, `next`, `item`) and avoid `val` bindings after effects. Record `op` and inputs in post-state. Check invariants and replay seeded and directed ITF traces from `tests/web_settings/` through the public production route gate, `odin/websettings` transitions and the Hako store. Include real negative controls where a corrupted transition or mutant (such as clearing revocation or bypassing capacity) diverges at the intended step and field.
* Run `deps.py` package boundary checks confirming `odin/websettings` has no imports of `vendor`, `webhost`, `webcli`, `localweb`, `servicekeys`, or `odin/cmd`, and `odin/websettings/local` imports `odin/websettings` without importing `webhost` or `webcli`.
* Run native Odin tests in both checked debug mode and `-o:speed` mode with bad memory fatal and tracking allocator leak checks across `odin/websettings`, `odin/websettings/local`, and `tests/web_settings` (the public `odin/localweb` route decisions). The `odin/webhost` and `odin/webcli` wiring is private and is covered by the real HTTP journey, so the exact test lists of `verify:web-bootstrap` stay unchanged. Cover SQLite locking, corrupt DB refusal, capacity limit, token namespace exclusion, SHA-256 digest verification, and zero plaintext persistence.
* In `tests/web_settings/check.py`, drive real debug and speed `noko serve` processes over loopback HTTP on port 0 with isolated synthetic `HOME` and scratch directories created beneath `python3 -B scripts/odin_paths.py` (with `TMPDIR`, `TMP`, and `TEMP` redirected to the private run directory and cleaned on exit).
  * Verify unmounted default behavior reproduces all five pinned responses (`404` on read, `403` `invalid_csrf` on mutations without CSRF, and `404` even with valid CSRF).
  * Verify read-only mount (`NOKO_SETTINGS_PROFILE` only) allows `GET /api/v1/settings/api-keys` and refuses all four mutations with `403`.
  * Verify writable mount (`NOKO_SETTINGS_PROFILE` and `NOKO_SETTINGS_WRITE_PROFILE`) covers missing-CSRF `403`, wrong origin/host/profile/intent/legacy headers `403`, invalid JSON/field/scope/name/non-empty-GET `400`, oversized body `413`, unknown-key revoke `404`, key issuance `201` with one-time `noko_` token, metadata-only `GET` read-back, policy `PUT` toggle, monotonic `DELETE` revocation and idempotent repeat, `POST /api/v1/settings/server/open` returning the bound loopback URL and `enabled: true` without side effects, raw SQLite file inspection proving the plaintext token never exists on disk, and process restart read-back confirming durable policy and revoked key state.
* Add `verify:web-settings` to `mise.toml` depending on `["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls"]` and include it in `tasks.test.depends` without altering any existing task.
* Riela verification runs diff and scope checks plus serial `verify:web-settings`, `verify:worker-settings`, `verify:web-bootstrap`, and `verify:service-keys`. Independent Neon review inspects hardcoding, readability, product behavior, proof integrity, and test integrity before acceptance.

## Limitations

* `POST /api/v1/settings/server/open` projects the bound loopback URL and enabled status only. It does not launch a desktop browser, open a window, or modify OS settings.
* Ordinary HTTP issuance creates `Client` keys only. Worker-bound keys and pairing redemption remain excluded on loopback HTTP.
* Issued API keys are stored and managed durably for the loopback settings surface, while `/graphql` bearer verification remains unchanged by this scoped task.
* The settings routes stay unmounted by default to preserve pinned Riela compatibility and D25 loopback safety until an operator supplies the explicit startup profile environment variables.
* Lean covers revocation monotonicity, secret non-persistence, and bounded capacity on the pure model. Quint covers the finite state machine with bounded capacity and lock-failure paths. Neither proves SQLite C internals or kernel filesystem locking.
