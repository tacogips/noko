# IMPL-03A Wave 3H: Official Plugin — Wrike (5 Libs, 3 Tier Binaries, Manifest)

**Plan ID**: `p3a-13-plugin-wrike`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-notion-wrike.md`
**Depends On**: `p3a-02-workspace-plugin-scaffold`
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md` (§§1, 4.2, 5 `D21-11`, 6.2); `formal/NokoSpec/Plugins/Productivity/WrikeTier.lean`

---

## 1. Intent, Context, and Ownership

Implement the cross-platform Rust-native **Wrike** official plugin under `crates/plugins/wrike/` (5 library crates + `noko-plugin.toml`) and its 3 compile-time tier-isolated CLI binaries (`bins/noko-wrike-{reader,writer,admin}/`), covering all 69 cumulative capabilities, `D21-11` remediations (checked `i64` coercion rejecting out-of-range floats like `1e30`, symlink-refusing `noko-fsafe` file sink, exact `(https, host, 443)` redirect check + non-GET `RefuseRedirects`, portable `tokio::net::TcpListener` OAuth callback), `noko-kinko` token persistence, and specialist tracker correlation reconciliation support.

### Write Ownership

- **writePaths**: `crates/plugins/wrike/noko-plugin.toml`, `crates/plugins/wrike/core/src`, `crates/plugins/wrike/core/tests`, `crates/plugins/wrike/read/src`, `crates/plugins/wrike/read/tests`, `crates/plugins/wrike/write/src`, `crates/plugins/wrike/write/tests`, `crates/plugins/wrike/admin/src`, `crates/plugins/wrike/admin/tests`, `crates/plugins/wrike/cli/src`, `crates/plugins/wrike/cli/tests`, `bins/noko-wrike-reader/src`, `bins/noko-wrike-writer/src`, `bins/noko-wrike-admin/src`, `impl-plans/active/p3a-13-plugin-wrike.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, any crate `Cargo.toml`, `crates/sdk/*`, `crates/foundation/*`, `crates/tooling/*`, or sibling `crates/plugins/*`.
- Do NOT link `write`/`admin` into `noko-wrike-reader` or `admin` into `noko-wrike-writer`.
- Do NOT use `unsafe`, `std::env::var*` in library crates, or `"gateway"` in user-facing output (`D12`; keep `WRIKE_GATEWAY_*` env vars, `WRIKE_GATEWAY_OAUTH_<FINGERPRINT>_<HOST>` kinko key, and `riela/wrike-gateway-*` workflow aliases internal only).
- Keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Stdin-only `kinko` secret persistence: `crates/foundation/noko-kinko/src/lib.rs:KinkoClient`.
- Portable OAuth loopback & browser opener: `crates/sdk/noko-oauth/src/{listener.rs:LoopbackListener, browser.rs:{BrowserOpener, PlatformBrowserOpener, TokioProcessSpawner}}`.
- Redirect & retry primitives: `crates/foundation/noko-httpx/src/redirect.rs`, `crates/foundation/noko-retry/src/lib.rs`, `formal/NokoSpec/Plugins/Productivity/WrikeTier.lean`.

---

## 3. Deliverables and Contracts

1. **`noko-plugin-wrike-core`** (`crates/plugins/wrike/core/src/`):
   - 11 error codes, 7 exit codes (`0, 2, 3, 4, 5, 6, 70`) with `highest_severity` lattice (`highest_severity(&[]) == 0` and `highest_severity(xs) >= x` for all `x`), `Secret` (`zeroize::Zeroizing<String>`, redacted `Display`/`Debug`).
   - `WrikeValue` with checked `i64` coercion rejecting out-of-range whole floats (e.g., `1e30`, `NaN`, `inf`) with `VALIDATION_ERROR` (`D21-11`), `WrikeIdentifier`, declarative `Definition`/`Registry` (`Reader < Writer < Admin`), 11 argument binding kinds (`Path`, `Query`, `QueryList`, `QueryJSON`, `BodyJSON`, `BodyForm`, `Scope`, `Page`, `FilePath`, `DestinationPath`, `Container`).
   - `HostPolicy` (`www.wrike.com`, `app-eu.wrike.com`, `app-us2.wrike.com`, HTTPS port `443`, `/api/v4`; exact `(https, host, 443)` redirect match, cross-host GET redirect strips `Authorization`, non-GET `RefuseRedirects` per `D21-11`).
   - `RetryPolicy` (max 3 attempts, 0.5s base, 8s cap, 30s elapsed, deterministic 20% jitter, single uncounted `401` refresh guarded by `did_refresh`, empty non-GET retry-safe set), `noko-fsafe` `CreateExclusive` complete-or-absent symlink-refusing file sink (`D21-11`).
   - Hand-written GraphQL subset (`<= 64 KiB`, `<= 10` root fields, `<= 8` depth), SDL printer, executor/projector, SDK facade, 5-env-var auth (`WRIKE_GATEWAY_{API_CLIENT_ID,API_CLIENT_SECRET,ACCESS_TOKEN,API_BASE_URL,OAUTH_CALLBACK_PORT}`) + `noko-kinko` record store (`WRIKE_GATEWAY_OAUTH_<FINGERPRINT>_<HOST>`, stdin-only, 15s timeout, 1 MiB cap), and portable `tokio::net::TcpListener` loopback callback (`127.0.0.1`, resume-once guard).
   - Specialist bounded 10-page correlation reconciliation helper (`reconcile_outbox`: truncated traversal, repeated cursor, or `matches != 1` never promotes an uncertain write to `Delivered`).
2. **`noko-plugin-wrike-read`** (`core` only): 33 query capabilities across 14 resource domains (`accounts`, `attachments`, `comments`, `contacts`, `customfields`, `folders`, `groups`, `projects`, `spaces`, `tasks`, `timelogs`, `users`, `webhooks`, `workflows`) + typed read client.
3. **`noko-plugin-wrike-write`** (`core, read`): 27 create/update mutations (`workhierarchy`, `collaboration`, `people`, attachment uploads) + typed write client (supporting `[noko-correlation:<eventId>]`/`[riela-correlation:<eventId>]` markers).
4. **`noko-plugin-wrike-admin`** (`core, read, write`): 9 delete mutations with `DeletionConfirmation` (`responseIdentifier` / `validatedRequestIdentifierOnEmptyData`) + typed admin client.
5. **`noko-plugin-wrike-cli` & 3 Thin Binaries**: Argv parser (rejecting 19 forbidden flags), `graphql query|query-file|schema|search|operation`, `auth oauth2|status|logout`, composition root separating CLI vs facade `kinko` resolution; `bins/noko-wrike-{reader,writer,admin}/src/main.rs`.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - NEVER cast `f64 as i64` unchecked (Rust saturates or hides overflow instead of returning `VALIDATION_ERROR`); check `v.is_finite() && v.fract() == 0.0 && v >= (i64::MIN as f64) && v < 9_223_372_036_854_775_808.0` (exact `i64` representable range!).
  - NEVER follow non-443 ports or non-GET redirects, and always strip `Authorization` on cross-host allowlisted GET redirects (`D21-11`).
- **Test Cases (input -> expected)**:
  - Whole float `1e30` in `WrikeValue` coercion -> `VALIDATION_ERROR` (no panic/truncation).
  - File download through symlinked parent -> refused by `noko-fsafe`, 0 bytes written.
  - Non-GET redirect, non-443 redirect (`https://www.wrike.com:8443`), or unlisted host -> refused; cross-host GET redirect (`www.wrike.com` -> `app-eu.wrike.com`) -> strips `Authorization`.
  - Second `401` (`did_refresh = true`) -> terminal auth failure, 0 retries; non-GET `500` -> `outcomeUnknown`, 0 retries.
  - Specialist reconciliation with truncated 10-page scan, repeated cursor, or `matches != 1` -> never promotes uncertain write to `Delivered`.
  - `highest_severity(&[]) == 0` and `highest_severity(xs) >= x` for every `x` in `xs`.
  - All 3 binaries `--help`/`--version`/SDL -> zero `"gateway"` substrings.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-wrike-core -p noko-plugin-wrike-read -p noko-plugin-wrike-write -p noko-plugin-wrike-admin -p noko-plugin-wrike-cli -p noko-wrike-reader -p noko-wrike-writer -p noko-wrike-admin -- --check`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-wrike-core -p noko-plugin-wrike-read -p noko-plugin-wrike-write -p noko-plugin-wrike-admin -p noko-plugin-wrike-cli -p noko-wrike-reader -p noko-wrike-writer -p noko-wrike-admin --all-targets --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-wrike-core -p noko-plugin-wrike-read -p noko-plugin-wrike-write -p noko-plugin-wrike-admin -p noko-plugin-wrike-cli -p noko-wrike-reader -p noko-wrike-writer -p noko-wrike-admin --locked`

### Completion Criteria

- [ ] All 5 Wrike library crates, 3 tier binaries, and `noko-plugin.toml` implemented and tested offline `--locked`.
- [ ] D21-11, WrikeTier, specialist reconciliation, D12, EnvMap isolation, and `< 1000`-line limits verified; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Planning)
- **Status**: Ready for Wave 3 execution after `p3a-02`.

### Session: 2026-11-29 (Step 6, partial)
- **Status**: In Progress. Added preliminary core policy primitives and focused unit tests.
- **Partial-source verification**: Scoped offline format and Clippy checks passed; scoped nextest passed 4 tests. These checks do not establish acceptance of the unfinished plugin.
- **Remaining**: Implement the full core transport, file sink, GraphQL, authentication and SDK; all tier capabilities and clients; CLI and binaries; and complete all acceptance verification. The completion criteria remain unchecked.

### Session: 2026-11-29 (Step 6 continuation)
- Added tier capability metadata and executor-backed clients, bounded correlation traversal, authentication configuration and token-store seam, GraphQL parse limits, and CLI parsing and local search.
- **Remaining**: Concrete transport, exclusive file sink, GraphQL execution and SDL, OAuth flow, deletion confirmation integration, complete typed clients, and end-to-end CLI execution and verification. The completion criteria remain unchecked.

### Session: 2026-11-29 (Step 6 second continuation)
- Added bounded HTTP transport, tier-specific SDL, deletion confirmation and specialist task helpers. The exclusive file sink currently fails closed.
- **Remaining**: Safe exclusive file publication, operational GraphQL executor and CLI, OAuth, retries, complete typed clients, and acceptance verification. The completion criteria remain unchecked.

### Session: 2026-12-03 (P11-CAP-WRIKE-CLI)
- Added tier-composed CLI execution, schema reference expansion, authentication commands, and mock-backed tier and access-denial tests.
- **Remaining**: The core OAuth API currently requires its file token store; the planned kinko-backed CLI persistence and a successful CLI OAuth flow tested with an injected browser remain open. Full plugin completion criteria remain unchecked.
- **Verification**: See `target/IMPL-07/evidence/P11-CAP-WRIKE-CLI/` for scoped checks and their exit statuses.
