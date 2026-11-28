# IMPL-03A Wave 3E: Official Plugin — Google Marketing (6 Libs, 4 Disjoint Binaries, Manifest)

**Plan ID**: `p3a-08-plugin-google-marketing`
**Status**: Ready
**Parent Umbrella**: `impl-plans/active/p3-plugin-gmarketing-gservice.md`
**Depends On**: `p3a-02-workspace-plugin-scaffold`
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md` (§§1, 2, 3.5, 5 `D21-07`, 6.2); `formal/NokoSpec/Plugins/Google/MarketingServicePolicy.lean`; `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean`

---

## 1. Intent, Context, and Ownership

Implement the Rust-native **Google Marketing** official plugin under `crates/plugins/google-marketing/` (6 library crates + `noko-plugin.toml`) and its 4 mutually disjoint compile-time tier-isolated CLI binaries (`bins/noko-google-marketing-{reader,writer,deleter,admin}/`) covering Google Ads v25, AdSense v2, AdMob v1/v1beta, Analytics Data v1beta, and Search Console Webmasters v3 / URL Inspection v1, with strict `plan | validate | apply` gates, `500_000_000` micros cap, and non-repeating multi-step `manager-links` apply.

### Write Ownership

- **writePaths**: `crates/plugins/google-marketing/noko-plugin.toml`, `crates/plugins/google-marketing/core/src`, `crates/plugins/google-marketing/core/tests`, `crates/plugins/google-marketing/read/src`, `crates/plugins/google-marketing/read/tests`, `crates/plugins/google-marketing/write/src`, `crates/plugins/google-marketing/write/tests`, `crates/plugins/google-marketing/remove/src`, `crates/plugins/google-marketing/remove/tests`, `crates/plugins/google-marketing/admin/src`, `crates/plugins/google-marketing/admin/tests`, `crates/plugins/google-marketing/cli/src`, `crates/plugins/google-marketing/cli/tests`, `bins/noko-google-marketing-reader/src`, `bins/noko-google-marketing-writer/src`, `bins/noko-google-marketing-deleter/src`, `bins/noko-google-marketing-admin/src`, `impl-plans/active/p3a-08-plugin-google-marketing.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, any crate `Cargo.toml`, `crates/sdk/*`, `crates/foundation/*`, `crates/tooling/*`, or sibling `crates/plugins/*`.
- Do NOT cross-link any pair of `{read, write, remove, admin}` (all 4 binaries are strictly mutually disjoint!).
- Do NOT build the deprecated `google-marketing` reader alias (`D14`, `D15`, `D21-07`).
- Do NOT use `unsafe`, `std::env::var*` in library crates, or `"gateway"` in user-facing output (`D12`). Keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Marketing sub-product role matrix: `crates/sdk/noko-google-auth/src/product.rs:{GoogleProduct, GoogleRole, MarketingSubProduct, scopes_for}`.
- Browser OAuth seam: `crates/sdk/noko-oauth/src/browser.rs:{BrowserOpener, PlatformBrowserOpener, TokioProcessSpawner}`.
- Single-shot `RefuseRedirects` client & private storage: `crates/foundation/noko-httpx/src/client.rs`, `crates/sdk/noko-google-auth/src/storage/provider.rs`.

---

## 3. Deliverables and Contracts

1. **`noko-plugin-gmarketing-core`** (`crates/plugins/google-marketing/core/src/`):
   - `MarketingMode { Reader, Writer, Deleter, Admin }`, 8 error codes, `Product { GoogleAds, AdSense, AdMob, AnalyticsData, SearchConsole }`.
   - Strict profile config loader rejecting unknown keys, duplicate profile IDs, `token_path == config_path` collision, and missing Google Ads developer token.
   - `noko-fsafe` `PinStrict` + `RequireSingleLink` token store + per-path refresh lock; single-shot `RefuseRedirects` REST client (empty retry-safe set); full catalog descriptor table (implemented, planned, excluded rows including `trends.api`).
2. **`noko-plugin-gmarketing-read`** (`core` only): Read-only clients for Google Ads v25 (`accessible-customers`, `search`, agency GAQL, keyword ideas), AdSense v2 & AdMob v1/v1beta report/list readers, Analytics Data v1beta (`metadata`, `runReport`, `checkCompatibility`), Search Console Webmasters v3 & URL Inspection v1 (with strict single-object no-duplicate-key JSON scanner).
3. **`noko-plugin-gmarketing-write`** (`core` only): Google Ads atomic `googleAds:mutate` Search campaign builder (`<= 500_000_000` micros budget cap; `plan | validate | apply` requiring `--confirm-customer-id` on `apply`) and AdMob native ad-unit **`plan`-only** builder (rejecting `validate`/`apply`).
4. **`noko-plugin-gmarketing-remove`** (`core` only): Google Ads `{collection}:mutate` removal builder across 6 collections with customer-bound resource-name validation (`plan | validate | apply`, requiring `--confirm-customer-id` + `--confirm-resource-name` on `apply`).
5. **`noko-plugin-gmarketing-admin`** (`core` only): Google Ads manager-link (`invite -> lookup -> accept`, non-repeating state machine recording completed steps so failure at step 2/3 never repeats step 1; `plan | validate | apply` requiring `--confirm-manager-customer-id` + `--confirm-client-customer-id`) and `createCustomerClient` (`plan | apply`).
6. **`noko-plugin-gmarketing-cli` & 4 Thin Binaries**: Shared flag parser (`--no-browser` only valueless flag), `catalog`, `auth login|status|logout` forwarding `--product` to `noko-google-auth::product::scopes_for` (enforcing `GoogleOAuthScope` role matrix), `TierHandler` trait; 4 disjoint thin binaries under `bins/noko-google-marketing-{reader,writer,deleter,admin}/src/main.rs`.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - `plan` MUST issue 0 network requests; `validate` MUST force `validateOnly: true`; `apply` MUST fail locally before any network call on mismatched confirmation flags or budget `> 500_000_000` micros.
  - `auth login --product adsense|analytics-data|search-console` on non-reader binaries and `--product admob` on `deleter`/`admin` MUST fail via `noko_google_auth::product::scopes_for` returning `None`.
- **Test Cases (input -> expected)**:
  - `plan` for campaign/remove/manager-link/create-client -> 0 network requests, deterministic JSON plan.
  - `validate` -> sends `validateOnly: true`; `apply` with mismatched `--confirm-*` or budget `500_000_001` micros -> local rejection, 0 network calls.
  - `admob adunits create-native apply` -> rejected (plan-only).
  - `auth login --product adsense` under `writer` -> rejected by Marketing role matrix.
  - `manager-links link apply` failing on step 2 (`lookup`) or step 3 (`accept`) -> stops immediately, 0 repeated calls to `invite`.
  - `token_path == config_path` or duplicate profile ID -> rejected before I/O.
  - All 4 binaries `--help` / `--version` -> zero `"gateway"` substrings.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-gmarketing-core -p noko-plugin-gmarketing-read -p noko-plugin-gmarketing-write -p noko-plugin-gmarketing-remove -p noko-plugin-gmarketing-admin -p noko-plugin-gmarketing-cli -p noko-google-marketing-reader -p noko-google-marketing-writer -p noko-google-marketing-deleter -p noko-google-marketing-admin -- --check`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-gmarketing-core -p noko-plugin-gmarketing-read -p noko-plugin-gmarketing-write -p noko-plugin-gmarketing-remove -p noko-plugin-gmarketing-admin -p noko-plugin-gmarketing-cli -p noko-google-marketing-reader -p noko-google-marketing-writer -p noko-google-marketing-deleter -p noko-google-marketing-admin --all-targets --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-gmarketing-core -p noko-plugin-gmarketing-read -p noko-plugin-gmarketing-write -p noko-plugin-gmarketing-remove -p noko-plugin-gmarketing-admin -p noko-plugin-gmarketing-cli -p noko-google-marketing-reader -p noko-google-marketing-writer -p noko-google-marketing-deleter -p noko-google-marketing-admin --locked`

### Completion Criteria

- [ ] All 6 Google Marketing library crates, 4 disjoint binaries, and `noko-plugin.toml` implemented and tested offline `--locked`.
- [ ] MarketingServicePolicy/GoogleOAuthScope invariants, D21-07, D12, EnvMap isolation, and `< 1000`-line limits verified; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Planning)
- **Status**: Ready for Wave 3 execution after `p3a-02`.

### Session: 2026-11-29 (Step 6 partial implementation)
- **Status**: In Progress. Added local mutation safety checks, manager-link progress state, OAuth scope selection, and fail-closed help/version entrypoints with focused unit tests.
- **Remaining**: Product REST clients, profile configuration, secure token storage, OAuth operations, catalog, mutation builders and network dispatch, tier command handling, and complete behavioral verification. Completion criteria remain unchecked.
- **Review**: Formal integrity and adversarial review are downstream; no acceptance is claimed.

### Session: 2026-11-29 (Step 6 continuation)
- **Status**: In Progress. Added tier command routes, scoped OAuth and private storage integration, profile validation for explicitly configured profiles, product reader requests, campaign and removal operations, manager-link and customer-client operations, catalog entries, and focused tests.
- **Verification**: Scoped offline formatting and clippy passed; nextest passed 30 tests. Logs are in `tmp/impl-03a-p3a-plugins-google-productivity/p3a-08-plugin-google-marketing/check-agent-12-{fmt,clippy,nextest}.log`.
- **Outstanding**: Full manager-link validation remains unresolved because a validate-only invitation does not create the resource required by lookup and acceptance. Default profile discovery, complete catalog and reader coverage, and end-to-end OAuth/provider behavior require further verification. Both completion criteria remain unchecked.
