# IMPL-03A Wave 4B: Official Plugin — Google Service (6 Libs, 5 Tier Binaries, Manifest)

**Plan ID**: `p3a-09-plugin-google-service`
**Status**: Ready
**Parent Umbrella**: `impl-plans/active/p3-plugin-gmarketing-gservice.md`
**Depends On**: `p3a-02-workspace-plugin-scaffold`, `p3a-03-google-auth-extensions`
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

- Shared RS256 signer & pre-truncation OAuth client: `crates/sdk/noko-google-auth/src/{rs256.rs:Rs256Signer, oauth_client.rs:OAuthClient, storage/provider.rs:StoredTokenProvider}`.
- Browser OAuth seam: `crates/sdk/noko-oauth/src/browser.rs:{BrowserOpener, PlatformBrowserOpener, TokioProcessSpawner}`.
- HMAC-SHA-256 signing & replay markers: `ring::hmac::{Key, HMAC_SHA256, sign, verify}` + `crates/foundation/noko-fsafe/src/lib.rs` exclusive `0700`/`0600` file creation.

---

## 3. Deliverables and Contracts

1. **`noko-plugin-gservice-core`** (`crates/plugins/google-service/core/src/`):
   - 14 error codes & exit statuses (`0..=6`), recursive token/key redactor, strict lossless JSON value codec (rejecting duplicate keys, invalid numbers, lone surrogates, nesting `> 4096`), 31 resource/input validators (Service Usage, IAM, Projects, API Keys, Billing, Quotas including `>= -1`, 17 OAuth scope aliases, 5 service aliases).
   - Shared call plumbing (`RefuseRedirects`, empty retry-safe set, multi-token `Scrubber`, read-only GET operation poller with injected `Clock` checking `now >= deadline` BEFORE and AFTER every `sleep = min(interval, remaining)` per `D21-08`).
   - Service-account & external credential loaders reusing `noko_google_auth::{FsafePrivateStorage, StoredTokenProvider, Rs256Signer, OAuthClient}` (mapping `OAuthClientError::ReauthRequired` -> `AUTH_REQUIRED` with `{ oauthError, oauthErrorSubtype, reauthenticationRequired: true, automaticRetry: false }`).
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
  - `OAuthClient` receiving HTTP `400` `invalid_grant` + `invalid_rapt` (with 2000-char `error_description`) -> `AUTH_REQUIRED` with `reauthenticationRequired: true`, `automaticRetry: false`.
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

### Session: 2026-11-29 (Step 4 Planning)
- **Status**: Ready for Wave 4 execution after `p3a-02` and `p3a-03`.
