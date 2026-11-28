# P3 Official Plugins: Google Analytics, Google Documents, and Google Calendar Implementation Plan

**Plan ID**: `p3-plugin-ganalytics-gdocs-gcal`
**Status**: Ready (Umbrella — IMPL-03A Owner-Authorized; Delegated to Child Plans `p3a-05-plugin-google-analytics`, `p3a-06-plugin-google-documents`, `p3a-07-plugin-google-calendar`)
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md#32-google-analytics-cratespluginsgoogle-analytics`, `#33-google-documents-docs-sheets-and-drive-cratespluginsgoogle-documents`, `#34-google-calendar-cratespluginsgoogle-calendar`, `#5-upstream-defect-remediation-ledger-d21`, `#62-per-module-models-and-required-proved-theorems`
**Created**: 2026-11-28
**Last Updated**: 2026-11-29

---

## 1. Intent, Context, and IMPL-03A Owner Authorization

This umbrella plan specifies three official Google plugins sharing Layer 1 `noko-google-auth` and governed by `DocsCalendarMutate.lean` and `GoogleOAuthScope.lean`:

1. **Google Analytics** (`crates/plugins/google-analytics/`, unit `noko-google-analytics`, **3 binaries**: `noko-google-analytics-{reader,writer,admin}`)
2. **Google Documents — Docs, Sheets, Drive** (`crates/plugins/google-documents/`, unit `noko-google-documents`, **6 disjoint binaries**: `noko-google-{docs,sheet,drive}-{reader,writer}`)
3. **Google Calendar** (`crates/plugins/google-calendar/`, unit `noko-google-calendar`, **2 binaries**: `noko-google-calendar-{reader,writer}`)

**Total**: 3 workspace plugin packages, 3 `noko-plugin.toml` manifests, 3 archive units, and **11 standalone/plugin binaries**.

**Scoped Owner Authorization (`IMPL-03A`)**: Per `design-docs/specs/architecture.md` §7.1, the project owner's scoped `IMPL-03A` authorization supersedes the earlier pre-implementation D17/D21 gate note. Execution is delegated to focused 1-plugin child plans `p3a-05-plugin-google-analytics.md`, `p3a-06-plugin-google-documents.md`, and `p3a-07-plugin-google-calendar.md` (after `p3a-01a`, `p3a-01b`, and `p3a-02`).

### Non-Goals and Pitfalls to Avoid

- NEVER link higher-tier crates into lower-tier binaries, and NEVER link `read` into `noko-google-{docs,sheet,drive}-writer` (Google Documents reader/writer binaries are strictly disjoint).
- NEVER build deprecated alias binary `google-documents` (`D14`, `D15`, `D21-07`).
- NEVER drop `outcomeUnknown: true` on non-GET Google Analytics failures after request hand-over OR after `200`/2xx headers followed by response-sink `localIO`, body-read, or cancellation failure (`D21-03`).
- NEVER blindly retry Drive resumable upload chunks on `5xx`, non-`308` `3xx`, early `2xx`, or transport errors; NEVER reject valid zero-progress `308` (`next_offset == offset` within `stalled_count < 3`) or accept absent `Range` when `offset > 0` (`D21-05`).
- NEVER classify a non-`GET` raw `calendarAPI` request as read-level (even if `access = "read"` or targeting `/freeBusy`); NEVER retry a no-response Calendar mutation failure without `Foundation.Httpx.Failure.notDispatched == true` or when `cause ∈ {Timeout, Canceled, Reset}` at ANY stage including `StageDNS` (`D21-06`).
- NEVER emit `"gateway"` in user-facing help, SDL headers, errors, or manifest descriptions (`D12`); preserve legacy env vars and `riela/*` workflow IDs strictly at the internal compatibility boundary.

---

## 2. Deliverables and Crate Specifications

### Task 1: Google Analytics (`crates/plugins/google-analytics/`)

- **Crates** (`unsafe_code = "forbid"`):
  - `noko-plugin-ganalytics-core`: 11 error codes, 7 exit codes (`0, 2, 3, 4, 5, 6, 70`), `SecretValue` (`zeroize`), 3 tiers (`reader < writer < admin`), 12 OAuth scopes / 13 requirements, 5 API service specs (`analyticsadmin.{v1beta,v1alpha}`, `analyticsdata.{v1beta,v1alpha}`, `tagmanager.v2`), names-only `KnownTier` registry (110 writer mutations, 59 admin mutations, 8 admin queries), resource-name validator (`<= 1024` chars, segment `<= 128`, no `.`/`..`), strict GraphQL subset parser (`<= 64 KiB`, nesting `<= 16`, depth `<= 8`, `<= 10` query roots, `1` mutation root), normalized profile uniqueness validator (`D21-03`: rejects literal and `NormalizeEnvComponent` collisions before any env/file lookup), `noko-fsafe` `PinStrict` + `RequireSingleLink` profile/token storage + per-path refresh mutex, host/redirect guard (production API hosts isolated from OAuth hosts; non-GET `RefuseRedirects`; GET same-host HTTPS allowlist with `resend_body = false`), and `analytics_map_failure(is_get, did_refresh, dispatch_outcome, http_status, response_state)` implementing `DocsCalendarMutate.analyticsMapFailure` (`D21-03`):
    - Non-GET empty retry-safe set; single uncounted `401` refresh (`!did_refresh` -> refresh & resend once; second `401` -> `AUTHENTICATION_FAILED` exit 3, `outcomeUnknown: false`).
    - Proven pre-dispatch (`http_status = None`, `dispatch_outcome = NotDispatched`) -> `outcomeUnknown: false`, zero resends.
    - No-status post-handoff (`http_status = None`, `dispatch_outcome != NotDispatched`) OR `2xx` headers with `IncompleteSinkIO | IncompleteCancelled | IncompleteBodyIO` -> **`outcomeUnknown: true`**, recovery guidance, zero resends (`FILE_OPERATION_FAILED` exit 6 for `IncompleteSinkIO`; `TRANSPORT_FAILED` exit 5 otherwise).
    - Non-GET `429` (`RATE_LIMITED`), `5xx` (`UPSTREAM_UNAVAILABLE`), unexpected non-2xx -> `outcomeUnknown: true`, zero resends; `400/401(after refresh)/403/404/409/422` -> `outcomeUnknown: false`, zero resends.
  - `noko-plugin-ganalytics-read` (`core`): 119 reader query capabilities & GA/GTM shapes.
  - `noko-plugin-ganalytics-write` (`core, read`): 110 writer mutations & input shapes.
  - `noko-plugin-ganalytics-admin` (`core, read, write`): 8 admin queries + 59 admin delete/manage mutations (verbatim `Confirm(targetPathArg)` check on every delete).
  - `noko-plugin-ganalytics-cli` (`core`): CLI parser rejecting all 19 forbidden flags; local GraphQL preflight (`PreparedGraphQL`) strictly before `noko-google-auth` bootstrap (`D21-04`).
- **Manifest & Binaries**:
  - `crates/plugins/google-analytics/noko-plugin.toml`: `read`/`write`/`admin` pinned to `noko-google-analytics-{reader,writer,admin}` with `host_scopes = []` and canonical `noko/google-analytics-*` + legacy `riela/google-analytics-gateway-*` IDs.
  - `bins/noko-google-analytics-{reader,writer,admin}/`: `reader` forbids `write, admin`; `writer` forbids `admin`.

### Task 2: Google Documents — Docs, Sheets, Drive (`crates/plugins/google-documents/`)

- **Crates** (`unsafe_code = "forbid"`):
  - `noko-plugin-gdocs-core`: `DocProduct` (`Docs | Sheets | Drive`), `DocRole` (`Reader | Writer`), single least-privilege OAuth scope per `(product, role)`, 14 error codes & exits (`0, 2, 3, 4, 5`), names-only command/flag catalog (`FORBIDDEN_COMMAND` exit 2), 40 Docs & 69 Sheets `batchUpdate` discriminators, bounded JSON validator (nesting `<= 128`, nodes `<= 16384`), `RefuseRedirects` transport with `DispatchTracker`, `noko-fsafe` `PinStrict` + `RequireSingleLink` token store with one-time legacy migration, inline-only SDK policy (timeout 30s clamped `0.01..=600s`, concurrency `1..=64`, queue `<= 256`, response cap 8 MiB clamped `1..=64 MiB`, deny-all default `FileAccessPolicy`, staged UUID v4 output cleanup).
  - `noko-plugin-gdocs-read` (`core`): Docs read (1), Sheets read (7, including read-side `POST` data-filter/metadata queries), Drive read (18, `--page-all` 1..=100 default 10, bounded download/export with `--max-bytes`/`--overwrite`).
  - `noko-plugin-gdocs-write` (`core` only; forbids `read`): Docs write (2), Sheets write (10), Drive write (19, exact-id confirm, `STALE_REMOTE_STATE` precondition, `--acknowledge-broad-access`, and `ResumableUploader` implementing `D21-05` & `DocsCalendarMutate.uploadChunkStep`):
    - `256 KiB` chunks, `64 MiB` total cap, approved HTTPS hosts (`www.googleapis.com`, `upload.googleapis.com`; no port/userinfo/fragment), `RefuseRedirects`.
    - Final `2xx` accepted ONLY when `end == total` (early `2xx` -> terminal `OUTCOME_UNKNOWN` exit 5).
    - HTTP `308`: validate updated `Location` host; absent `Range` valid ONLY when `offset == 0` (`next_offset = 0`), present `Range: bytes=0-<last>` requires `0 <= last < total - 1` (`next_offset = last + 1`); regression (`< offset`) or overshoot (`> end` / `>= total`) -> `PROVIDER_ERROR`; forward progress resets `stalled_count = 0`; valid zero progress (`next_offset == offset`) allowed iff `stalled_count < 3` (incrementing `stalled_count`, else `PROVIDER_ERROR`); `5xx`, non-`308` `3xx`, and post-dispatch transport failures -> `OUTCOME_UNKNOWN` (zero resends).
  - `noko-plugin-gdocs-cli` (`core`): CLI parser, dry-run, `auth`, `config validate`, `doctor`, `noko-google-auth` runner.
- **Manifest & Binaries**:
  - `crates/plugins/google-documents/noko-plugin.toml`: 6 actions (`docs-read`, `docs-write`, `sheet-read`, `sheet-write`, `drive-read`, `drive-write`) pinned to the 6 disjoint binaries (`host_scopes = []`).
  - `bins/noko-google-{docs,sheet,drive}-{reader,writer}/`: readers forbid `write`; writers forbid `read`.

### Task 3: Google Calendar (`crates/plugins/google-calendar/`)

- **Crates** (`unsafe_code = "forbid"`):
  - `noko-plugin-gcal-core`: 12 error codes, 7 exit codes (`0..=6`), `CalendarMode` (`Reader | Writer`), TOML subset config (`[storage]`, `[write_retry]`, `[[credentials]]`, `[[accounts]]`, `[[calendars]]` alias; env `NOKO_GOOGLE_CALENDAR_*` -> `GOOGLE_CALENDAR_GATEWAY_*` -> `CALENDAR_GATEWAY_*`), `noko-fsafe` `PinStrict` + `RequireSingleLink` token store + migration, validators (search, freeBusy, recurrence/reminders), Calendar v3 models/cursors, GraphQL text scanner (single root, no aliases/fragments/directives/variables/introspection), method-first `raw_api_token_use(method, access)` (`D21-06`: all non-`GET` unconditionally `TokenUse::Write`), and disjoint positive-evidence `cal_write_retry` (`D21-01`, `D21-06`):
    - Reads are single-shot; mutations use `RefuseRedirects`.
    - `status = Some(s)`: `429` or qualifying all-rate-limit `403` (`1..=16`, `<= 64 KiB`) retries up to `max_retries` (`0..=5`, default `3`) iff `Retry-After <= 60s`; `5xx` -> `MUTATION_OUTCOME_UNKNOWN`; other `3xx`/`4xx` -> terminal (`401/403` auth, `404` `EVENT_NOT_FOUND`, `410` `SYNC_TOKEN_EXPIRED`, else `PROVIDER_API_ERROR` exit 6).
    - `status = None`: requires `failure.not_dispatched() == true` and `cause ∉ {Timeout, Canceled, Reset}` at ANY stage including `Stage::Dns`; allows retry strictly on `(Stage::Dns, {NoSuchHost, DnsTemporary, NetworkUnreachable, Other})` or `(Stage::Connect, {ConnectionRefused, NetworkUnreachable})`; all other cases -> `MUTATION_OUTCOME_UNKNOWN` (exit 5, zero retries).
  - `noko-plugin-gcal-read` (`core`): `calendarList`, `events list/get`, typed `freeBusy` (`calendar.freebusy` scope), read-level raw `calendarAPI`, `0700` confined cache prune.
  - `noko-plugin-gcal-write` (`core, read`): `event create|update|delete` (UUID v4 conference request IDs), write-level raw `calendarAPI`, dry-run `MutationPreview`.
  - `noko-plugin-gcal-cli` (`core`): Shared CLI parser, bounded `noko-fsafe` input loaders, hosted `noko-google-auth` runner.
- **Manifest & Binaries**:
  - `crates/plugins/google-calendar/noko-plugin.toml`: `read`/`write` pinned to `noko-google-calendar-{reader,writer}` (`host_scopes = []`).
  - `bins/noko-google-calendar-{reader,writer}/`: `reader` forbids `write`.

---

## 3. Invariants and Required Test Cases

- **Google Analytics (`D21-03`, `D21-04`)**:
  - Profiles `team-prod` and `team_prod` -> rejected with `VALIDATION_ERROR` before env/file access.
  - Non-GET pre-dispatch cancel -> `outcomeUnknown: false`, 0 resends; post-handoff cancel -> `outcomeUnknown: true`, 0 resends.
  - Non-GET `200` headers followed by sink `localIO` write failure -> `FILE_OPERATION_FAILED` (exit 6), `outcomeUnknown: true`, 0 resends.
  - Non-GET `401` once -> single uncounted refresh & resend; second `401` -> `AUTHENTICATION_FAILED` (exit 3), `outcomeUnknown: false`, 0 resends.
  - Delete mutation with mismatched `confirm` -> rejected locally, 0 API calls.
  - Local GraphQL syntax/tier error -> fails before `gcloud` bootstrap (`D21-04`).
- **Google Documents (`D21-05`)**:
  - `noko-google-docs-writer` invoked with read command -> `FORBIDDEN_COMMAND` (exit 2), 0 API calls.
  - Drive `308` with absent `Range` at `offset = 0` -> retries up to 3 times (`stalled_count` 1..=3), 4th stall -> `PROVIDER_ERROR`; absent `Range` at `offset > 0` -> immediate `PROVIDER_ERROR`.
  - Drive `308` with `Range: bytes=0-(offset-1)` -> valid zero-progress (`stalled_count += 1 <= 3`); forward progress resets `stalled_count = 0`; regression (`next < offset`) or overshoot (`next > end` / `>= total`) or off-host `Location` -> `PROVIDER_ERROR`, 0 resends.
  - Drive early `2xx` (`end < total`), `5xx`, `302`, or post-dispatch transport error -> `OUTCOME_UNKNOWN` (exit 5), 0 resends.
- **Google Calendar (`D21-06`)**:
  - Raw `calendarAPI` `POST /freeBusy` with `access = "read"` in reader binary -> `WRITE_DISABLED`, 0 API calls; typed GraphQL `freeBusy` in reader binary -> succeeds with `calendar.freebusy`.
  - Mutation transport failure with `observer_attached = false` DNS fallback (`Cause::Other`) -> `MUTATION_OUTCOME_UNKNOWN`, 0 retries.
  - Mutation `(Stage::Dns, Cause::Timeout | Canceled | Reset)` even with `not_dispatched = true` -> `MUTATION_OUTCOME_UNKNOWN`, 0 retries.
  - Mutation HTTP `429` with `Retry-After: 10` -> retries up to `max_retries`; `500` -> `MUTATION_OUTCOME_UNKNOWN`, 0 retries.

---

## 4. Verification Commands and Completion Criteria

Executed only after the global D17 & D21 gate is satisfied:

1. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-ganalytics-core -p noko-plugin-ganalytics-read -p noko-plugin-ganalytics-write -p noko-plugin-ganalytics-admin -p noko-plugin-ganalytics-cli -p noko-plugin-gdocs-core -p noko-plugin-gdocs-read -p noko-plugin-gdocs-write -p noko-plugin-gdocs-cli -p noko-plugin-gcal-core -p noko-plugin-gcal-read -p noko-plugin-gcal-write -p noko-plugin-gcal-cli` -> exits `0`.
2. `CARGO_TERM_QUIET=true cargo clippy --all-targets -- -D warnings` (scoped to these 3 plugins) -> exits `0`.
3. `CARGO_TERM_QUIET=true cargo nextest run -p noko-archtest -p noko-release-units` -> confirms D19 tier isolation across all 11 binaries, D20 zero-core-coupling, and `noko-plugin.toml` manifest validity.

### Completion Criteria

- [ ] Global D17 & D21 prerequisites satisfied (including `DocsCalendarMutate.lean` and `GoogleOAuthScope.lean`)
- [ ] All 3 plugin packages, 11 tier-isolated binaries, and 3 `noko-plugin.toml` manifests implemented at 100% capability parity
- [ ] D21-01, D21-03, D21-04, D21-05, D21-06, D21-07 remediations verified by automated tests
- [ ] Zero `"gateway"` wording in user-facing output; macOS and Linux test/clippy/archtest suites pass

---

## 5. Progress Log

### Session: 2026-11-28 (Wave 3 Planning)
**Tasks Completed**: Plan authored against accepted `design-docs/specs/design-plugins-google-productivity.md`.
**Blockers**: Rust implementation gated by Global D17 & D21 Prerequisite.

## Related Plans

- **Governed By**: `w3-lean-google-docs-cal-mkt-svc.md` (`DocsCalendarMutate.lean`), `w3-lean-google-gmail-oauth.md` (`GoogleOAuthScope.lean`)
- **Siblings**: `p3-plugin-gmail.md`, `p3-plugin-gmarketing-gservice.md`, `p3-plugin-ocr-youtube.md`, `p3-plugin-notion-wrike.md`
