# IMPL-03A Wave 3D: Official Plugin — Google Calendar (4 Libs, 2 Tier Binaries, Manifest)

**Plan ID**: `p3a-07-plugin-google-calendar`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-ganalytics-gdocs-gcal.md`
**Depends On**: `p3a-02-workspace-plugin-scaffold`
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md` (§§1, 2, 3.4, 5 `D21-01`/`D21-06`, 6.2); `formal/NokoSpec/Plugins/Google/DocsCalendarMutate.lean`; `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean`

---

## 1. Intent, Context, and Ownership

Implement the Rust-native **Google Calendar** official plugin under `crates/plugins/google-calendar/` (4 library crates + `noko-plugin.toml`) and its 2 compile-time tier-isolated CLI binaries (`bins/noko-google-calendar-{reader,writer}/`), enforcing `D21-06` method-first raw `calendarAPI` classification and strictly disjoint positive-evidence mutation retry semantics.

### Write Ownership

- **writePaths**: `crates/plugins/google-calendar/noko-plugin.toml`, `crates/plugins/google-calendar/core/src`, `crates/plugins/google-calendar/core/tests`, `crates/plugins/google-calendar/read/src`, `crates/plugins/google-calendar/read/tests`, `crates/plugins/google-calendar/write/src`, `crates/plugins/google-calendar/write/tests`, `crates/plugins/google-calendar/cli/src`, `crates/plugins/google-calendar/cli/tests`, `bins/noko-google-calendar-reader/src`, `bins/noko-google-calendar-writer/src`, `impl-plans/active/p3a-07-plugin-google-calendar.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, any crate `Cargo.toml`, `crates/sdk/*`, `crates/foundation/*`, `crates/tooling/*`, or sibling `crates/plugins/*`.
- Do NOT link `noko-plugin-gcal-write` into `bins/noko-google-calendar-reader`.
- Do NOT use `unsafe`, `std::env::var*` in library crates, or `"gateway"` in user-facing surfaces (`D12`). Keep `NOKO_GOOGLE_CALENDAR_*` -> `GOOGLE_CALENDAR_GATEWAY_*` -> `CALENDAR_GATEWAY_*` env fallback internal only.
- Keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Storage, scopes, and bootstrap: `crates/sdk/noko-google-auth/src/{storage/provider.rs, product.rs:scopes_for, bootstrap.rs}`.
- Browser OAuth seam: `crates/sdk/noko-oauth/src/browser.rs:{BrowserOpener, PlatformBrowserOpener, TokioProcessSpawner}`.
- Positive-evidence HTTP dispatch: `crates/foundation/noko-httpx/src/{dispatch.rs:DispatchFailure, stage.rs:Stage, redirect.rs:RedirectPolicy}`.

---

## 3. Deliverables and Contracts

1. **`noko-plugin-gcal-core`** (`crates/plugins/google-calendar/core/src/`):
   - 12 error codes, 7 exit codes (`0..=6`), `CalendarMode { Reader, Writer }`, TOML subset config (`[storage]`, `[write_retry]`, `[[credentials]]`, `[[accounts]]`, `[[calendars]]` alias; env `NOKO_GOOGLE_CALENDAR_*` -> `GOOGLE_CALENDAR_GATEWAY_*` -> `CALENDAR_GATEWAY_*`).
   - `noko-fsafe` `PinStrict` + `RequireSingleLink` token store + one-time migration, validators (event search, freeBusy, recurrence/reminders), Calendar v3 models/cursors, GraphQL text scanner (single root field, no aliases/fragments/directives/variables/introspection).
   - Method-first `raw_api_token_use(method, access) -> TokenUse` (`D21-06`: every non-`GET` method is unconditionally `TokenUse::Write` regardless of `access = "read"` or path `/freeBusy` / `*/watch`; `GET` is `TokenUse::Read` for `"auto"`/`"read"` and `TokenUse::Write` for `"write"`; reader mode rejects all `TokenUse::Write` with `WRITE_DISABLED`, 0 API calls).
   - Strictly disjoint positive-evidence `cal_write_retry` (`DocsCalendarMutate.lean`, `D21-01`/`D21-06`):
     - Reads are single-shot; mutations use `RefuseRedirects`.
     - `status = Some(s)`: `429` or qualifying all-rate-limit `403` (`1..=16` entries, `<= 64 KiB` body) retries up to `max_retries` (`0..=5`, default `3`) iff `Retry-After <= 60s`; `5xx` -> `MUTATION_OUTCOME_UNKNOWN` (exit 5, 0 retries); other `3xx`/`4xx` -> terminal (`401/403` auth, `404` `EVENT_NOT_FOUND`, `410` `SYNC_TOKEN_EXPIRED`, else `PROVIDER_API_ERROR` exit 6).
     - `status = None`: requires `failure.not_dispatched() == true` and `cause ∉ {Timeout, Canceled, Reset}` at ANY stage including `Stage::Dns`; allows retry strictly on `(Stage::Dns, {NoSuchHost, DnsTemporary, NetworkUnreachable, Other})` or `(Stage::Connect, {ConnectionRefused, NetworkUnreachable})`; all other cases -> `MUTATION_OUTCOME_UNKNOWN` (exit 5, 0 retries).
2. **`noko-plugin-gcal-read`** (`core` only): `calendarList`, `events list|get`, typed GraphQL `freeBusy` (`calendar.freebusy` scope), read-level raw `calendarAPI`, `0700` confined cache prune.
3. **`noko-plugin-gcal-write`** (`core, read`): `event create|update|delete` (UUID v4 conference request IDs), write-level raw `calendarAPI`, dry-run `MutationPreview`.
4. **`noko-plugin-gcal-cli` & 2 Thin Binaries**: Shared CLI parser, bounded `noko-fsafe` input loaders, hosted `noko-google-auth` runner; `bins/noko-google-calendar-{reader,writer}/src/main.rs`.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - NEVER classify a `POST /freeBusy` raw `calendarAPI` call as read-level (only the typed GraphQL `freeBusy` query is reader-allowed with `calendar.freebusy` scope).
  - NEVER retry `(Stage::Dns, Cause::Other)` when `observer_attached == false` (`not_dispatched == false`) or `(Stage::Dns, Timeout | Canceled | Reset)` even when `not_dispatched == true`.
- **Test Cases (input -> expected)**:
  - Raw `calendarAPI` `POST /freeBusy` with `access = "read"` in `Reader` mode -> `WRITE_DISABLED`, 0 API calls; typed GraphQL `freeBusy` in `Reader` mode -> allowed with `calendar.freebusy`.
  - Unobserved DNS fallback (`not_dispatched = false`, `Cause::Other`) -> `MUTATION_OUTCOME_UNKNOWN`, 0 retries.
  - `(Stage::Dns, Timeout | Canceled | Reset)` with `not_dispatched = true` -> `MUTATION_OUTCOME_UNKNOWN`, 0 retries; `(Stage::Dns, NoSuchHost)` with `not_dispatched = true` -> retries up to `max_retries`.
  - HTTP `429` with `Retry-After: 10` -> retries; `Retry-After: 61` -> stops; `500` -> `MUTATION_OUTCOME_UNKNOWN`, 0 retries; `410` -> `SYNC_TOKEN_EXPIRED`.
  - Both binaries `--help` / `--version` -> zero `"gateway"` substrings.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-gcal-core -p noko-plugin-gcal-read -p noko-plugin-gcal-write -p noko-plugin-gcal-cli -p noko-google-calendar-reader -p noko-google-calendar-writer -- --check`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-gcal-core -p noko-plugin-gcal-read -p noko-plugin-gcal-write -p noko-plugin-gcal-cli -p noko-google-calendar-reader -p noko-google-calendar-writer --all-targets --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-gcal-core -p noko-plugin-gcal-read -p noko-plugin-gcal-write -p noko-plugin-gcal-cli -p noko-google-calendar-reader -p noko-google-calendar-writer --locked`

### Completion Criteria

- [ ] All 4 Google Calendar library crates, 2 tier binaries, and `noko-plugin.toml` implemented and tested offline `--locked`.
- [ ] D21-01, D21-06, D12, EnvMap isolation, and `< 1000`-line limits verified; Progress Log updated below.
- [x] Expose free-busy, method-first raw API authorization, restricted GraphQL dispatch, and token-store authentication through the tier binaries.
- [ ] Verify complete mocked OAuth login and refresh exchanges; OAuthClient supports an injected token endpoint for login, while the production refresh provider has a fixed endpoint.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Planning)
- **Status**: Ready for Wave 3 execution after `p3a-02`.

### Session: 2026-11-29 (Step 6 Implementation)
- **Status**: In Progress; completion criteria remain open.
- Added partial method-first authorization, retry classification, and a single-shot Calendar read client.
- Configuration, token storage and migration, validators, GraphQL, complete read and write operations, hosted CLI, tier binaries, and integration remain outstanding. Retry classification is not wired to HTTP dispatch.
- Formal review and final integration follow implementation and verification.

### Session: 2026-11-29 (Step 6 Continuation 1)
- Added a partial mutation client, basic CLI and tier entry points, and a restricted GraphQL scanner. The scanner is not connected to execution.
- Configuration, hosted authentication, raw API, bounded file inputs, dry run, validators, cache pruning and provider integration tests remain open.
- The HTTP foundation exposes dispatch evidence and an underlying I/O error; the writer uses these to retry only permitted proven pre-handoff failures.

### Session: 2026-12-03 (P11-CAP-GCAL)
- Added binary dispatch for typed free-busy, restricted GraphQL queries, raw Calendar API requests, and profile token-store authentication. Reader raw requests apply method-first authorization; mutation response retry decisions use the formal classifier.
- Added mock API and binary command coverage, private token-store migration and permission checks. Login requests the Calendar role scopes including `calendar.freebusy`.
- Complete mock OAuth exchange remains open: OAuthClient accepts an injected token endpoint, while the production refresh provider has a fixed endpoint. Direct access tokens have no locally inspectable scope metadata. Existing broader plan criteria remain open.

### Session: 2026-12-03 (P11-CAP-GCAL review repair)
- Rejected inline GraphQL arguments and documented that selection sets do not project returned data; dispatch arguments must be supplied separately as JSON.
- Added mock-only free-busy validation cases, authorization URL and loopback callback tests for both roles, and a loopback guard for the reader binary's denied raw POST.
- Refused redirects produce a terminal provider error; transport retries require positive dispatch evidence and an allowed cause. OAuth grants may include additional scopes when all requested scopes are present.
- A successful mocked OAuth exchange remains to be covered; OAuthClient supports endpoint injection.
