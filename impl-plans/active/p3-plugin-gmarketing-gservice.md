# P3 Official Plugins: Google Marketing and Google Service Implementation Plan

**Plan ID**: `p3-plugin-gmarketing-gservice`
**Status**: Ready (Umbrella — IMPL-03A Owner-Authorized; Delegated to Child Plans `p3a-08-plugin-google-marketing`, `p3a-09-plugin-google-service`)
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md#2-shared-google-auth-and-plugin-sdk-boundaries`, `#35-google-marketing-cratespluginsgoogle-marketing`, `#36-google-service-cratespluginsgoogle-service`, `#5-upstream-defect-remediation-ledger-d21`, `#62-per-module-models-and-required-proved-theorems`
**Created**: 2026-11-28
**Last Updated**: 2026-11-29

---

## 1. Intent, Context, and IMPL-03A Owner Authorization

This umbrella plan specifies two official Google plugins governed by `MarketingServicePolicy.lean` and `GoogleOAuthScope.lean`:

1. **Google Marketing** (`crates/plugins/google-marketing/`, unit `noko-google-marketing`, **4 strictly disjoint binaries**: `noko-google-marketing-{reader,writer,deleter,admin}`)
2. **Google Service** (`crates/plugins/google-service/`, unit `noko-google-service`, **5 tier-isolated binaries**: `noko-google-service-{reader,writer,deleter,admin,auth}`)

**Total**: 2 workspace plugin packages, 2 `noko-plugin.toml` manifests, 2 archive units, and **9 standalone/plugin binaries**.

**Scoped Owner Authorization (`IMPL-03A`)**: Per `design-docs/specs/architecture.md` §7.1, the project owner's scoped `IMPL-03A` authorization supersedes the earlier pre-implementation D17/D21 gate note. Execution is delegated to focused 1-plugin child plans `p3a-08-plugin-google-marketing.md` and `p3a-09-plugin-google-service.md` (with `p3a-03-google-auth-extensions.md` delivering Layer 1 `Rs256Signer` on workspace-pinned `ring` + `base64` + `zeroize` and pre-truncation structured `OAuthClient` per accepted design §2.1, superseding earlier references to `FileCredentialStore`, `OAuthCredentialVault`, and `rsa`/`pkcs8`/`sha2`).

### Non-Goals and Pitfalls to Avoid

- NEVER link sibling tier crates across `noko-google-marketing-{reader,writer,deleter,admin}` (all 4 are mutually disjoint) or across `noko-google-service-{auth,reader,writer,deleter,admin}` (`admin` links `read` + `admin` only, forbidding `write` and `remove`).
- NEVER build the deprecated `google-marketing` reader alias (`D14`, `D15`, `D21-07`).
- NEVER spawn `/usr/bin/openssl` or write temporary private-key files for service-account JWT signing — use `noko-google-auth::Rs256Signer` (workspace-pinned `ring` + `base64` + `zeroize`, `D21-08`).
- NEVER invoke macOS Keychain (`KEYCHAIN`) in Google Service (`D15`, `D19`, `D21-02`); `persistenceBackend` reports `"FILE"` or `"CUSTOM"` on both macOS and Linux.
- NEVER consume the Billing Admin `consumed-<planId>` replay marker on a failed validation/signature/expiry/fingerprint check, and NEVER issue `PUT /v1/<project>/billingInfo` before exclusively creating the `consumed-<planId>` marker (`noko-fsafe` `0700`/`0600`).
- NEVER repeat an earlier completed step during multi-step `manager-links link apply` if step 2 or 3 fails, and NEVER retry mutations across either plugin (empty retry-safe set, `RefuseRedirects`).
- NEVER emit `"gateway"` in user-facing CLI output, descriptions, or diagnostics (`D12`).

---

## 2. Deliverables and Crate Specifications

### Task 1: Google Marketing (`crates/plugins/google-marketing/`)

- **Crates** (`unsafe_code = "forbid"`):
  - `noko-plugin-gmarketing-core`: `MarketingMode` (`Reader | Writer | Deleter | Admin`), 8 error codes, `Product` (`GoogleAds | AdSense | AdMob | AnalyticsData | SearchConsole`), strict profile config loader (rejects unknown keys, duplicate IDs, `token_path == config_path` collision, missing Google Ads developer token), `noko-fsafe` `PinStrict` + `RequireSingleLink` token store + per-path refresh lock, single-shot `RefuseRedirects` REST client (empty retry-safe set), and full catalog descriptor table (implemented, planned, and excluded rows including `trends.api`).
  - `noko-plugin-gmarketing-read` (`core` only): Read-only clients for all 5 platforms — Google Ads v25 (`accessible-customers`, `search`, agency GAQL, keyword ideas), AdSense v2 & AdMob v1/v1beta report/list readers, Analytics Data v1beta (`metadata`, `runReport`, `checkCompatibility`), Search Console Webmasters v3 & URL Inspection v1 (strict single-object no-duplicate-key JSON scanner).
  - `noko-plugin-gmarketing-write` (`core` only; forbids `read`/`remove`/`admin`): Google Ads atomic `googleAds:mutate` Search campaign builder (`500_000_000` micros budget cap; `plan | validate | apply`) and AdMob native ad-unit `plan`-only builder.
  - `noko-plugin-gmarketing-remove` (`core` only; forbids `read`/`write`/`admin`): Google Ads `{collection}:mutate` removal builder across 6 collections with customer-bound resource-name validation (`plan | validate | apply`).
  - `noko-plugin-gmarketing-admin` (`core` only; forbids `read`/`write`/`remove`): Google Ads manager-link (`invite -> lookup -> accept`, non-repeating state machine; `plan | validate | apply`) and `createCustomerClient` (`plan | apply`).
  - `noko-plugin-gmarketing-cli` (`core` only): Shared flag parser (`--no-browser` only valueless flag), `catalog`, `auth login|status|logout` forwarding `--product` to `noko-google-auth` (enforcing `GoogleOAuthScope` role matrix), and `TierHandler` trait.
- **Manifest & Binaries**:
  - `crates/plugins/google-marketing/noko-plugin.toml`: `read`/`write`/`delete`/`admin` pinned to `noko-google-marketing-{reader,writer,deleter,admin}` (`host_scopes = []`), canonical `noko/google-marketing-*` IDs.
  - `bins/noko-google-marketing-{reader,writer,deleter,admin}/`: 4 mutually disjoint binaries verified by `noko-archtest`.

### Task 2: Google Service (`crates/plugins/google-service/`)

- **Crates** (`unsafe_code = "forbid"`):
  - `noko-plugin-gservice-core`: 14 error codes & exits (`0..=6`), recursive token/key redactor, strict lossless JSON value codec (rejecting duplicate keys, invalid numbers, lone surrogates, nesting `> 4096`), 31 resource/input validators (Service Usage, IAM, Projects, API Keys, Billing, Quotas including `>= -1`, 17 OAuth scope aliases, 5 service aliases), shared call plumbing (`RefuseRedirects`, empty retry-safe set, multi-token `Scrubber`, read-only GET operation poller with injected `Clock` checking deadline before AND after every `sleep = min(interval, remaining)` per `D21-08`), service-account & external credential loaders reusing Layer 1 `noko-google-auth` (`FsafePrivateStorage`, `StoredTokenProvider`, `Rs256Signer` on `ring` + `base64` + `zeroize`, and pre-truncation structured `OAuthClient` mapping `invalid_grant` + `invalid_rapt` -> `AUTH_REQUIRED` `{ oauthError, oauthErrorSubtype, reauthenticationRequired: true, automaticRetry: false }` per `D21-08`) and `noko-oauth` (`LoopbackListener`, `BrowserOpener` / `PlatformBrowserOpener<TokioProcessSpawner>`).
  - `noko-plugin-gservice-read` (`core` only): `services list|get`, `operations get`, `iam permissions test` (canonical `/v3/<project>:testIamPermissions`, fixing stray slash per `D21-08`), `api-keys list|get` (with fixed `429`/`RESOURCE_EXHAUSTED` -> `RATE_LIMITED` and `5xx` -> `PROVIDER_ERROR` mapping per `D21-08`), `billing accounts list|get`, `billing projects get`, `quotas limits|usage|overrides list`.
  - `noko-plugin-gservice-write` (`core` only; forbids `remove`/`admin`): `projects create` (rejecting `--billing-account` and directing operators to `noko-google-service-admin`), `services enable|disable|batch-enable`, `api-keys create|restrict|get-key-string`, `quotas overrides create|update`.
  - `noko-plugin-gservice-remove` (`core` only; forbids `write`/`admin`): `projects delete|undelete`, `api-keys delete|undelete`, `quotas overrides delete`.
  - `noko-plugin-gservice-admin` (`core, read`; forbids `write`/`remove`): `billing projects link|unlink plan|apply` with HMAC-SHA-256 signed plan (`>= 32`-byte key, 60..=3600s TTL), live billing fingerprint drift verification, and `noko-fsafe` `0700`/`0600` exclusive `consumed-<planId>` single-use replay marker created strictly BEFORE `PUT /v1/<project>/billingInfo`.
  - `noko-plugin-gservice-cli` (`core` only): Shared command frame, 5-step credential selection chain, `auth`/`oauth` command set, quota parser.
- **Manifest & Binaries**:
  - `crates/plugins/google-service/noko-plugin.toml`: `read`/`write`/`delete`/`admin`/`auth` pinned to `noko-google-service-{reader,writer,deleter,admin,auth}` (`host_scopes = []`), canonical `noko/google-service-*` + legacy `riela/google-service-gateway-{read,write}` aliases.
  - `bins/noko-google-service-{reader,writer,deleter,admin,auth}/`: `auth` links only `core, cli`; `reader` links `core, read, cli`; `writer` links `core, write, cli`; `deleter` links `core, remove, cli`; `admin` links `core, read, admin, cli`.

---

## 3. Invariants and Required Test Cases

- **Google Marketing (`MarketingServicePolicy.lean`, `GoogleOAuthScope.lean`)**:
  - `plan` for campaign/remove/manager-link/create-client -> 0 network requests, emits deterministic plan JSON.
  - `validate` -> sends `validateOnly: true` only; never commits live changes.
  - `apply` with mismatched `--confirm-*` flag OR budget `> 500_000_000` micros -> fails locally with 0 network requests.
  - `admob adunits create-native apply` -> rejected (plan-only).
  - `auth login --product adsense` under `writer` binary -> rejected by Marketing role matrix.
  - `manager-links link apply` failing on step 2 (`lookup`) or step 3 (`accept`) -> stops immediately and records 0 repeated calls to step 1 (`invite`).
  - `token_path == config_path` or duplicate profile ID -> rejected before I/O.
- **Google Service (`MarketingServicePolicy.lean`, `D21-08`)**:
  - `projects create --billing-account ...` on `writer` -> rejected locally, directing to `noko-google-service-admin`.
  - `billing projects link apply` with tampered digest, invalid HMAC, expired TTL (`now >= expiresAt`), or drifted live fingerprint -> fails without writing `consumed-<planId>` and with 0 `PUT /billingInfo` calls.
  - `billing projects link apply` replayed with an already-consumed `planId` -> rejected (`ALREADY_CONSUMED`) with 0 `PUT /billingInfo` calls.
  - `APIKeysClient` receiving HTTP `429` or `RESOURCE_EXHAUSTED` -> `RATE_LIMITED`; HTTP `503` -> `PROVIDER_ERROR` (not `FAILED_PRECONDITION`).
  - `OAuthClient` receiving `invalid_grant` + `invalid_rapt` -> `AUTH_REQUIRED` with `reauthenticationRequired: true`, `automaticRetry: false`.
  - `iam permissions test` request path -> exact `/v3/<project>:testIamPermissions` (no stray `/:testIamPermissions`).
  - Operation poller with `FakeClock` -> checks deadline both before and after sleep (`sleep = min(interval, remaining)`), stops cleanly at `now >= deadline`, issues GET requests only.
  - Service-account JWT signer -> signs in-process with zero `openssl` subprocess execution and zero temp key files.

---

## 4. Verification Commands and Completion Criteria

Executed only after the global D17 & D21 gate is satisfied:

1. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-gmarketing-core -p noko-plugin-gmarketing-read -p noko-plugin-gmarketing-write -p noko-plugin-gmarketing-remove -p noko-plugin-gmarketing-admin -p noko-plugin-gmarketing-cli -p noko-plugin-gservice-core -p noko-plugin-gservice-read -p noko-plugin-gservice-write -p noko-plugin-gservice-remove -p noko-plugin-gservice-admin -p noko-plugin-gservice-cli` -> exits `0`.
2. `CARGO_TERM_QUIET=true cargo clippy --all-targets -- -D warnings` (scoped to these 2 plugins) -> exits `0`.
3. `CARGO_TERM_QUIET=true cargo nextest run -p noko-archtest -p noko-release-units` -> confirms strict tier disjointness across all 9 binaries, zero cross-plugin dependencies, and valid `noko-plugin.toml` manifests.

### Completion Criteria

- [ ] Global D17 & D21 prerequisites satisfied (including `MarketingServicePolicy.lean` and `GoogleOAuthScope.lean`)
- [ ] All 2 plugin packages, 9 tier-isolated binaries, and 2 `noko-plugin.toml` manifests implemented at 100% capability parity
- [ ] All D21-02, D21-07, D21-08 remediations verified by automated tests on macOS and Linux
- [ ] Zero `"gateway"` wording in user-facing output; all tests, clippy, `noko-archtest`, and `noko-release-units` pass

---

## 5. Progress Log

### Session: 2026-11-28 (Wave 3 Planning)
**Tasks Completed**: Plan authored against accepted `design-docs/specs/design-plugins-google-productivity.md`.
**Blockers**: Rust implementation gated by Global D17 & D21 Prerequisite.

## Related Plans

- **Governed By**: `w3-lean-google-docs-cal-mkt-svc.md` (`MarketingServicePolicy.lean`), `w3-lean-google-gmail-oauth.md` (`GoogleOAuthScope.lean`)
- **Siblings**: `p3-plugin-gmail.md`, `p3-plugin-ganalytics-gdocs-gcal.md`, `p3-plugin-ocr-youtube.md`, `p3-plugin-notion-wrike.md`
