# IMPL-03A Wave 4B: Official Plugin — Google Service (6 Libs, 5 Tier Binaries, Manifest)

**Plan ID**: `p3a-09-plugin-google-service`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-gmarketing-gservice.md`
**Depends On**: None in `IMPL-03A-CONT` (prior prerequisites `p3a-02-workspace-plugin-scaffold` and `p3a-03-google-auth-extensions` completed at HEAD `13fa4ab`)
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md` (§§1, 2.1, 3.6, 5 `D21-02`/`D21-08`, 6.2); `formal/NokoSpec/Plugins/Google/MarketingServicePolicy.lean`; `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean`

---

## 1. Intent, Context, and Ownership

Implement the Rust-native **Google Service** official plugin under `crates/plugins/google-service/` (6 library crates + `noko-plugin.toml`) and its 5 compile-time tier-isolated CLI binaries (`bins/noko-google-service-{reader,writer,deleter,admin,auth}/`), delivering all `D21-08` fixes (pre-truncation `invalid_rapt` -> `AUTH_REQUIRED`, APIKeys `429`/`5xx` mapping, canonical `/v3/<project>:testIamPermissions`, in-process `Rs256Signer`, `RefuseRedirects`, pre/post-sleep poll deadline checks, and HMAC-SHA-256 single-use Billing Admin replay markers).

### Write Ownership

- **writePaths**: `crates/plugins/google-service/noko-plugin.toml`, `crates/plugins/google-service/core/src`, `crates/plugins/google-service/core/tests`, `crates/plugins/google-service/read/src`, `crates/plugins/google-service/read/tests`, `crates/plugins/google-service/write/src`, `crates/plugins/google-service/write/tests`, `crates/plugins/google-service/remove/src`, `crates/plugins/google-service/remove/tests`, `crates/plugins/google-service/admin/src`, `crates/plugins/google-service/admin/tests`, `crates/plugins/google-service/cli/src`, `crates/plugins/google-service/cli/tests`, `bins/noko-google-service-reader/src`, `bins/noko-google-service-writer/src`, `bins/noko-google-service-deleter/src`, `bins/noko-google-service-admin/src`, `bins/noko-google-service-auth/src`, `impl-plans/active/p3a-09-plugin-google-service.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, any crate `Cargo.toml`, `crates/sdk/*`, `crates/foundation/*`, `crates/tooling/*`, or sibling `crates/plugins/*`.
- Do NOT spawn `/usr/bin/openssl` or create temp key files — reuse `noko_google_auth::Rs256Signer` (`D21-08`).
- Do NOT invoke macOS Keychain (`KEYCHAIN`) — `persistenceBackend` reports `"FILE"` or `"CUSTOM"` on both macOS and Linux (`D21-02`).
- Do NOT use `unsafe`, `std::env::var*` in library crates, or `"gateway"` in user-facing output (`D12`). Keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Shared RS256 signer, pre-truncation OAuth client, and descriptor-pinned storage lock: `crates/sdk/noko-google-auth/src/{rs256.rs:Rs256Signer, oauth_client.rs:OAuthClient, storage/unix.rs:{FsafePrivateStorage, RefreshLock}, env.rs:{explicit_credential, select_xdg_location, refresh_due}}`.
- Browser OAuth seam: `crates/sdk/noko-oauth/src/browser.rs:{BrowserOpener, PlatformBrowserOpener, TokioProcessSpawner}`.
- HMAC-SHA-256 signing & replay markers: `ring::hmac::{Key, HMAC_SHA256, sign, verify}` + `crates/foundation/noko-fsafe/src/{lib.rs, root.rs:Root}` exclusive `0700`/`0600` file creation.
- Sister-plugin & thin-binary conventions: `crates/plugins/google-marketing/cli/src/lib.rs:{TierHandler, run_with_env}`, `bins/noko-google-marketing-reader/src/main.rs:main`, `crates/foundation/noko-cliargs/src/lib.rs:Scanner`, `crates/foundation/noko-buildinfo/src/lib.rs:format_version`.
- Existing manifest baseline: `crates/plugins/google-service/noko-plugin.toml` is already scaffolded matching design §1.4; preserve its exact 5 action/executable/workflow_id bindings (`host_scopes = []`) and zero `"gateway"` user-facing descriptions.

---

## 3. Deliverables and Contracts

1. **`noko-plugin-gservice-core`** (`crates/plugins/google-service/core/src/`):
   - 14 error codes & exit statuses (`0..=6`), recursive token/key redactor, strict lossless JSON value codec (rejecting duplicate keys, invalid numbers, lone surrogates, nesting `> 4096`), 31 resource/input validators (Service Usage, IAM, Projects, API Keys, Billing, Quotas including `>= -1`, 17 OAuth scope aliases, 5 service aliases).
   - Shared call plumbing (`RefuseRedirects`, empty retry-safe set, multi-token `Scrubber`, read-only GET operation poller with injected `Clock` checking `now >= deadline` BEFORE and AFTER every `sleep = min(interval, remaining)` per `D21-08`).
   - Service-account, stored, and external credential provider (`ServiceCredentialProvider` in `noko-plugin-gservice-core`): preserves credential precedence via `noko_google_auth::env::{explicit_credential, select_xdg_location, refresh_due}` and `noko_google_auth::storage::FsafePrivateStorage` (`lock_refresh` -> `RefreshLock::{read, write}` for persisted stored credentials; in-memory `tokio::sync::Mutex` with zero disk write-back for external `TOKEN_STORE_JSON`/`TOKEN_STORE_PATH`; in-process `Rs256Signer` + `OAuthClient::exchange_jwt_assertion` for service accounts). MUST NOT route production stored/external OAuth refresh through `noko_google_auth::bootstrap::production_token_provider`, `StoredTokenProvider`, or `GoogleOAuthTokenCodec` (which collapse non-2xx provider JSON details into generic `AuthError::AuthRequired`). Instead, calls `noko_google_auth::OAuthClient::refresh_token` directly (injected `Arc<dyn noko_oauth::HttpTransport>`, single attempt, zero retry) and propagates `OAuthClientError::ReauthRequired(detail)` untouched into `ServiceError::AuthRequired` so the command error envelope preserves `{ oauthError: "invalid_grant", oauthErrorSubtype: "invalid_rapt", reauthenticationRequired: true, automaticRetry: false }` with zero stored-file mutation and zero downstream service calls (`D21-08`).
2. **`noko-plugin-gservice-read`** (`core` only): `services list|get`, `operations get`, `iam permissions test` (exact canonical `/v3/<project>:testIamPermissions`, no stray `/:testIamPermissions`), `api-keys list|get` (mapping `429`/`RESOURCE_EXHAUSTED` -> `RATE_LIMITED` and `5xx` -> `PROVIDER_ERROR`, fixing catch-all `FAILED_PRECONDITION`), `billing accounts list|get`, `billing projects get`, `quotas limits|usage|overrides list`.
3. **`noko-plugin-gservice-write`** (`core` only): `projects create` (rejecting `--billing-account` and directing to `noko-google-service-admin`), `services enable|disable|batch-enable`, `api-keys create|restrict|get-key-string`, `quotas overrides create|update`.
4. **`noko-plugin-gservice-remove`** (`core` only): `projects delete|undelete`, `api-keys delete|undelete`, `quotas overrides delete`.
5. **`noko-plugin-gservice-admin`** (`core, read`): `billing projects link|unlink plan|apply` with `ring::hmac::HMAC_SHA256` signed plan (`>= 32`-byte key, `60..=3600s` TTL), live billing fingerprint drift check, and `noko-fsafe` `0700`/`0600` exclusive `consumed-<planId>` single-use replay marker created strictly BEFORE `PUT /v1/<project>/billingInfo` (and NEVER created on any prior validation/HMAC/expiry/fingerprint failure).
6. **`noko-plugin-gservice-cli` & 5 Thin Binaries**: Shared command frame, 5-step credential selection chain, `auth`/`oauth` command set, quota parser; 5 thin binaries (`auth`: `core,cli`; `reader`: `core,read,cli`; `writer`: `core,write,cli`; `deleter`: `core,remove,cli`; `admin`: `core,read,admin,cli`).

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Billing `apply` MUST verify signature, digest, expiry (`now < expires_at`), and live fingerprint BEFORE creating `consumed-<planId>`, and MUST exclusively create `consumed-<planId>` BEFORE issuing `PUT /v1/<project>/billingInfo`.
  - `noko-google-service-auth` runs 0 API operations; `writer` rejects `--billing-account` and delete/undelete; `admin` rejects write/remove.
- **Test Cases (input -> expected)**:
  - `projects create --billing-account ...` on `writer` -> rejected locally directing to `noko-google-service-admin`, 0 API calls.
  - Billing `apply` with tampered digest, bad HMAC, expired TTL (`now >= expires_at`), or drifted fingerprint -> fails with 0 `consumed-<planId>` file written and 0 `PUT /billingInfo` calls; replay of already-consumed `planId` -> `ALREADY_CONSUMED`, 0 `PUT` calls.
  - `APIKeysClient` receiving `429`/`RESOURCE_EXHAUSTED` -> `RATE_LIMITED`; HTTP `503` -> `PROVIDER_ERROR`.
  - Normal-command end-to-end regression (`noko-plugin-gservice-core` + `noko-plugin-gservice-cli`) with a fake token transport returning HTTP `400` `invalid_grant` + `error_subtype: "invalid_rapt"` (with a 2000-char `error_description` and embedded secret tokens) for BOTH (a) an expired persisted stored credential (`FsafePrivateStorage::lock_refresh`) AND (b) an expired refreshable external credential (`TOKEN_STORE_JSON` / `TOKEN_STORE_PATH`): assert exactly 1 token-refresh attempt, 0 retries, 0 downstream Google Service API calls, unchanged persisted stored token file bytes on failure, zero leaked secrets, and complete command JSON error envelope `AUTH_REQUIRED` carrying `{ oauthError: "invalid_grant", oauthErrorSubtype: "invalid_rapt", reauthenticationRequired: true, automaticRetry: false }`.
  - `iam permissions test` URL -> exact `/v3/<project>:testIamPermissions`; operation poller with `FakeClock` checks deadline before & after sleep, GET only.
  - Service-account JWT signed via `noko_google_auth::Rs256Signer` with 0 subprocesses; all 5 binaries `--help`/`--version` -> zero `"gateway"` substrings.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-gservice-core -p noko-plugin-gservice-read -p noko-plugin-gservice-write -p noko-plugin-gservice-remove -p noko-plugin-gservice-admin -p noko-plugin-gservice-cli -p noko-google-service-reader -p noko-google-service-writer -p noko-google-service-deleter -p noko-google-service-admin -p noko-google-service-auth -- --check`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-gservice-core -p noko-plugin-gservice-read -p noko-plugin-gservice-write -p noko-plugin-gservice-remove -p noko-plugin-gservice-admin -p noko-plugin-gservice-cli -p noko-google-service-reader -p noko-google-service-writer -p noko-google-service-deleter -p noko-google-service-admin -p noko-google-service-auth --all-targets --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-gservice-core -p noko-plugin-gservice-read -p noko-plugin-gservice-write -p noko-plugin-gservice-remove -p noko-plugin-gservice-admin -p noko-plugin-gservice-cli -p noko-google-service-reader -p noko-google-service-writer -p noko-google-service-deleter -p noko-google-service-admin -p noko-google-service-auth --locked`

### Completion Criteria

- [ ] All 6 Google Service library crates, 5 tier binaries, and `noko-plugin.toml` implemented and tested offline `--locked`.
- [ ] All D21-02, D21-08, MarketingServicePolicy, D12, EnvMap isolation, and `< 1000`-line limits verified; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-12-03 (P11-CAP-GSERVICE review repair)
- Added concrete-handler routing tests for all 16 admin commands and all 10 auth/OAuth commands, asserting neither tier denial nor an unavailable-handler response. The existing probe matrix still covers authorization across tiers. Full credential-to-network admin read coverage and explicit auth profile selection remain open.

### Session: 2026-12-03 (P11-CAP-GSERVICE)
- Implemented auth and OAuth command routing, PKCE loopback login, credential status and refresh, logout and revocation using the existing private credential store and provider.
- Shared the reader dispatch with the admin binary. Service Usage mutations now consume the required deadline-bounded GET poller; the design explicitly requires polling, so the poller was retained.
- Added synthetic OAuth, service-account status, admin read, and polling coverage. The tier matrix exercises the shared frame with a probe rather than every concrete binary handler; full end-to-end credential-to-admin-read coverage and explicit auth profile selection remain open. Package-scoped formatting, offline locked strict Clippy, the 28-test offline nextest run, and the rule scan passed; evidence is under `target/IMPL-07/evidence/P11-CAP-GSERVICE/`. Overall plan completion criteria remain unchecked.

### Session: 2026-11-29 (Step 4 IMPL-03A-CONT Planning)
- **Status**: Ready for parallel Wave 1 execution in `IMPL-03A-CONT` on top of HEAD `13fa4ab` (`DES-GSERVICE-01` accepted by Step 3 design review).

### Session: 2026-11-29 (Step 6 partial implementation)
- Added read-side API Keys error classification and canonical IAM permissions path helpers with unit tests; these helpers are not yet wired to HTTP requests or commands.
- The credential provider, request clients, billing replay protection, CLI and tier binaries remain to be implemented. Both completion criteria remain open.

### Session: 2026-11-29 (Step 6 continuation 1)
- Added partial credential refresh, read/write/delete request construction, signed billing plan and replay marker primitives, and tier-aware CLI framing with tests.
- The binaries still use unavailable handlers. Credential selection and service-account authentication, operation dispatch, quota operations, command envelopes, and end-to-end regressions remain open. Billing marker crash durability needs verification. Both completion criteria remain unchecked.

### Session: 2026-11-29 (Step 6 continuation 2)
- Added credential selection and service-account signing, deadline-aware polling, quota request builders, and a billing HTTP client that syncs the replay directory before issuing an update.
- Command integration and complete end-to-end security and policy verification remain open. Completion criteria remain unchecked pending those results.
- Wired operational reader, writer, deleter and billing commands to single-attempt transport and shared credential selection; an external-credential `invalid_rapt` command regression passes. Auth/OAuth commands, admin reads, persisted-credential command regression, response-body rate-limit mapping and complete command envelopes remain open.
