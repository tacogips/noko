# IMPL-03A Wave 3B: Official Plugin — Google Analytics (5 Libs, 3 Tier Binaries, Manifest)

**Plan ID**: `p3a-05-plugin-google-analytics`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-ganalytics-gdocs-gcal.md`
**Depends On**: `p3a-02-workspace-plugin-scaffold`
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md` (§§1, 2, 3.2, 5 `D21-01`/`D21-03`/`D21-04`, 6.2); `formal/NokoSpec/Plugins/Google/DocsCalendarMutate.lean`; `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean`

---

## 1. Intent, Context, and Ownership

Implement the Rust-native **Google Analytics** official plugin under `crates/plugins/google-analytics/` (5 library crates + `noko-plugin.toml`) and its 3 compile-time tier-isolated CLI binaries (`bins/noko-google-analytics-{reader,writer,admin}/`), covering all 296 cumulative GraphQL root fields across GA4 Admin, GA4 Data, and Tag Manager v2 plus D21-03 response-completion-aware non-GET failure classification and D21-04 preflight-before-bootstrap.

### Write Ownership

- **writePaths**: `crates/plugins/google-analytics/noko-plugin.toml`, `crates/plugins/google-analytics/core/src`, `crates/plugins/google-analytics/core/tests`, `crates/plugins/google-analytics/read/src`, `crates/plugins/google-analytics/read/tests`, `crates/plugins/google-analytics/write/src`, `crates/plugins/google-analytics/write/tests`, `crates/plugins/google-analytics/admin/src`, `crates/plugins/google-analytics/admin/tests`, `crates/plugins/google-analytics/cli/src`, `crates/plugins/google-analytics/cli/tests`, `bins/noko-google-analytics-reader/src`, `bins/noko-google-analytics-writer/src`, `bins/noko-google-analytics-admin/src`, `impl-plans/active/p3a-05-plugin-google-analytics.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, any crate `Cargo.toml`, `crates/sdk/*`, `crates/foundation/*`, `crates/tooling/*`, or sibling `crates/plugins/*`.
- Do NOT use `unsafe`, `std::env::var*` in library crates, or `"gateway"` in user-facing output (`D12`). Keep legacy `GOOGLE_ANALYTICS_GATEWAY_*` env fallback and `riela/google-analytics-gateway-*` aliases strictly at internal boundaries.
- Keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Storage, scope matrix, and bootstrap: `crates/sdk/noko-google-auth/src/{storage/provider.rs:StoredTokenProvider, product.rs:scopes_for, bootstrap.rs, http_auth.rs:AuthMiddleware}`.
- Browser OAuth seam: `crates/sdk/noko-oauth/src/browser.rs:{BrowserOpener, PlatformBrowserOpener, TokioProcessSpawner}`.
- GraphQL catalog & bounds: `crates/sdk/noko-tool-kit/src/{catalog.rs, sdl.rs, search.rs, graphql/mod.rs}`.
- Dispatch classification: `crates/foundation/noko-httpx/src/{dispatch.rs:DispatchFailure, stage.rs:Outcome, redirect.rs:RedirectPolicy}`.

---

## 3. Deliverables and Contracts

1. **`noko-plugin-ganalytics-core`** (`crates/plugins/google-analytics/core/src/`):
   - 11 domain error codes, 7 exit codes (`0, 2, 3, 4, 5, 6, 70`), `SecretValue` (`zeroize::Zeroizing<String>`, redacted `Display`/`Debug`/`Serialize`), 3 tiers (`Reader < Writer < Admin`), 12 OAuth scopes / 13 requirements, 5 API service specs (`analyticsadmin.{v1beta,v1alpha}`, `analyticsdata.{v1beta,v1alpha}`, `tagmanager.v2`).
   - Names-only `KnownTier` registry (110 writer mutations, 59 admin mutations, 8 admin queries; zero write/admin code in `core`).
   - Resource-name validator (`<= 1024` chars, segment `<= 128`, rejects `.`/`..`), strict GraphQL subset parser (`<= 64 KiB`, nesting `<= 16`, depth `<= 8`, `<= 10` query roots, `1` mutation root, strict variables), argument coercer/planner/executor/projector.
   - Normalized profile uniqueness validator (`D21-03`: rejects both literal and `normalize_env_component` collisions such as `team-prod` vs `team_prod` before any env or file I/O).
   - Hardened profile/token storage (`noko-fsafe` `PinStrict` + `require_single_link: true` + per-path refresh mutex) and host/redirect guard (isolating `analyticsadmin.googleapis.com`, `analyticsdata.googleapis.com`, `tagmanager.googleapis.com` from OAuth hosts; non-GET `RefuseRedirects`; GET same-host HTTPS allowlist with `resend_body = false`).
   - `analytics_map_failure(is_get, did_refresh, dispatch_outcome, http_status, response_state: ResponseCompletion)` matching `DocsCalendarMutate.lean` (`D21-03`):
     - Non-GET empty retry-safe set; single uncounted `401` refresh (`!did_refresh` -> refresh & resend once; second `401` -> `AUTHENTICATION_FAILED` exit 3, `outcomeUnknown: false`).
     - Proven pre-dispatch (`http_status = None`, `dispatch_outcome = NotDispatched`) -> `outcomeUnknown: false`, 0 resends.
     - No-status post-handoff (`http_status = None`, `dispatch_outcome != NotDispatched`) OR `2xx` headers followed by `IncompleteSinkIO | IncompleteCancelled | IncompleteBodyIO` -> **`outcomeUnknown: true`**, recovery guidance, 0 resends (`FILE_OPERATION_FAILED` exit 6 for `IncompleteSinkIO`; `TRANSPORT_FAILED` exit 5 otherwise).
     - Non-GET `429`/`5xx`/unexpected non-2xx -> `outcomeUnknown: true`, 0 resends; `400/401(after refresh)/403/404/409/422` -> `outcomeUnknown: false`, 0 resends.
2. **`read`, `write`, `admin`**:
   - `read` (`core`): 119 reader query capabilities & GA/GTM shapes.
   - `write` (`core, read`): 110 writer mutations & input shapes.
   - `admin` (`core, read, write`): 8 admin queries + 59 admin delete/manage mutations, enforcing verbatim `Confirm(targetPathArg)` echo on every delete before any API call.
3. **`noko-plugin-ganalytics-cli` & 3 Thin Binaries**:
   - CLI parser rejecting all 19 forbidden flags; local GraphQL preflight (`PreparedGraphQL`, single-read files) strictly before `noko-google-auth` bootstrap (`D21-04`).
   - 3 thin `bins/noko-google-analytics-{reader,writer,admin}/src/main.rs` entrypoints (`reader` links `core,read,cli`; `writer` links `core,read,write,cli`; `admin` links all).

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Split large capability tables across sub-modules (`capabilities/ga_admin.rs`, `capabilities/ga_data.rs`, `capabilities/gtm.rs`) so NO file approaches 1000 lines!
  - NEVER drop `outcomeUnknown: true` on non-GET HTTP `200` followed by sink `localIO`, body-read, or cancellation failure (`D21-03`).
- **Test Cases (input -> expected)**:
  - Profiles `team-prod` and `team_prod` -> `VALIDATION_ERROR` before env/file access.
  - Non-GET pre-dispatch cancel -> `outcomeUnknown: false`, 0 resends; post-handoff cancel -> `outcomeUnknown: true`, 0 resends.
  - Non-GET HTTP `200` + `IncompleteSinkIO` -> `FILE_OPERATION_FAILED` (exit 6), `outcomeUnknown: true`, 0 resends.
  - Non-GET `401` once -> 1 uncounted refresh & resend; second `401` -> `AUTHENTICATION_FAILED` (exit 3), `outcomeUnknown: false`, 0 resends.
  - Admin delete with mismatched `confirm` -> rejected locally, 0 network calls; local syntax/tier error -> fails before `gcloud` bootstrap (`D21-04`).
  - All 3 binaries `--help`, `--version`, SDL -> zero `"gateway"` substrings; `reader` denies writer/admin ops with 0 API calls.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-ganalytics-core -p noko-plugin-ganalytics-read -p noko-plugin-ganalytics-write -p noko-plugin-ganalytics-admin -p noko-plugin-ganalytics-cli -p noko-google-analytics-reader -p noko-google-analytics-writer -p noko-google-analytics-admin -- --check`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-ganalytics-core -p noko-plugin-ganalytics-read -p noko-plugin-ganalytics-write -p noko-plugin-ganalytics-admin -p noko-plugin-ganalytics-cli -p noko-google-analytics-reader -p noko-google-analytics-writer -p noko-google-analytics-admin --all-targets --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-ganalytics-core -p noko-plugin-ganalytics-read -p noko-plugin-ganalytics-write -p noko-plugin-ganalytics-admin -p noko-plugin-ganalytics-cli -p noko-google-analytics-reader -p noko-google-analytics-writer -p noko-google-analytics-admin --locked`

### Completion Criteria

- [ ] All 5 Google Analytics library crates, 3 tier binaries, and `noko-plugin.toml` implemented and tested offline `--locked`.
- [ ] D21-03, D21-04, D12, EnvMap isolation, and `< 1000`-line limits verified; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Planning)
- **Status**: Ready for Wave 3 execution after `p3a-02`.

### Session: 2026-11-29 (Step 6 Implementation)
- Added a standalone D21-03 failure classifier and focused tests. It is not yet connected to API execution.
- The capability catalog, GraphQL preparation and execution, storage, tier implementations, and CLI binaries remain outstanding. Completion criteria remain unchecked.
- Scoped formatting passed and nextest passed 2 tests. Scoped clippy failed on an unused import in sibling `crates/sdk/noko-google-auth/src/rs256.rs`; logs are under `tmp/impl-03a-p3a-plugins-google-productivity/p3a-05-plugin-google-analytics/`.

### Session: 2026-11-29 (Step 6 Continuation)
- Added privilege names, profile collision validation, bounded preflight, resource and endpoint guards, secret and scope helpers, and a `gaAccount` resolver with tests.
- The other 118 reader and 169 mutation capabilities, full runtime, auth and storage integration, CLI and binaries remain outstanding. The account resolver still lacks refresh and retry. Completion criteria remain unchecked.
- The earlier sibling clippy error cleared on the moving shared tree; final scoped checks are recorded in the plan-local evidence directory.

### Session: 2026-11-29 (Step 6 Second Continuation)
- Connected two reader queries and a partial CLI and three binaries, and added error mapping and a delete confirmation guard.
- The remaining 117 reader and 169 mutation capabilities, stored credential bootstrap, retry and refresh, complete CLI and delete integration remain outstanding. Completion criteria remain unchecked.

### Session: 2026-12-03 (P11 Google Analytics writer)
- Added writer mutation metadata and resolver wiring: 67 supported and 43 unsupported of 110 writer mutations. Unsupported operations fail closed; see `target/IMPL-07/evidence/P11-PLUG-GA-WRITE/unsupported.md`.
- Verification evidence is recorded under `target/IMPL-07/evidence/P11-PLUG-GA-WRITE/`; overall plugin completion criteria remain open.

### Session: 2026-12-03 (P11 Google Analytics admin and reader follow-up)
- Registered the complete reader resolver groups in the writer and admin binaries. Tag Manager list inputs retain the page token and omit the unsupported page size; loopback tests cover collection response shaping.
- Extended supported admin mutations and resource validation; remaining unsupported operations are recorded in `target/IMPL-07/evidence/P11-PLUG-GA-ADMIN2/unsupported.md`. Slice verification evidence is recorded in the same directory. Overall plugin completion criteria remain open.
