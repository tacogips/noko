# P3 Official Plugins: Notion and Wrike Implementation Plan

**Plan ID**: `p3-plugin-notion-wrike`
**Status**: Ready (Umbrella — IMPL-03A Owner-Authorized; Delegated to Child Plans `p3a-12-plugin-notion`, `p3a-13-plugin-wrike`)
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md#41-notion-cratespluginsnotion`, `#42-wrike-cratespluginswrike`, `#5-upstream-defect-remediation-ledger-d21`, `#62-per-module-models-and-required-proved-theorems`
**Created**: 2026-11-28
**Last Updated**: 2026-11-29

---

## 1. Intent, Context, and IMPL-03A Owner Authorization

This umbrella plan specifies two cross-platform Productivity official plugins governed by `NotionTier.lean` and `WrikeTier.lean`:

1. **Notion** (`crates/plugins/notion/`, unit `noko-notion`, **2 binaries**: `noko-notion-{reader,writer}`, including version-1 `publishPage` & `uploadLocalFile` interception, `publish-blocks`, and hardened loopback `serve`)
2. **Wrike** (`crates/plugins/wrike/`, unit `noko-wrike`, **3 binaries**: `noko-wrike-{reader,writer,admin}`, including specialist tracker outbox & 10-page read-only reconciliation compatibility)

**Total**: 2 workspace plugin packages, 2 `noko-plugin.toml` manifests, 2 archive units, and **5 standalone/plugin binaries**.

**Scoped Owner Authorization (`IMPL-03A`)**: Per `design-docs/specs/architecture.md` §7.1, the project owner's scoped `IMPL-03A` authorization supersedes the earlier pre-implementation D17/D21 gate note. Execution is delegated to focused 1-plugin child plans `p3a-12-plugin-notion.md` and `p3a-13-plugin-wrike.md` (after `p3a-01a`, `p3a-01b`, and `p3a-02`).

### Non-Goals and Pitfalls to Avoid

- NEVER link `write` into `noko-notion-reader`, NEVER link `write` or `admin` into `noko-wrike-reader`, and NEVER link `admin` into `noko-wrike-writer`.
- NEVER let Notion workflow `config.localFileRoots` widen host-authorized roots (`{NOKO_WORKFLOW_WORKING_DIR} ∪ {NOKO_ARTIFACT_DIR?} ∪ NOKO_PLUGIN_ALLOWED_READ_ROOTS`), NEVER resolve relative upload paths against `NOKO_PLUGIN_ROOT` cwd, and NEVER accept missing/non-absolute `NOKO_WORKFLOW_WORKING_DIR` in workflow-action mode.
- NEVER retry `publishPage` automatically once `non_idempotent_succeeded == true` (force `is_retryable = false`, `retry_after = None`, `effect_outcome = Unknown`, returning structured `publishPage incomplete: <json>`).
- NEVER duplicate `[notionDiagnostics ...]` suffixes on nested `ensurePagePath` failures, and NEVER use grapheme-cluster checks for `SafeFilename` (reject `/`, `\`, NUL, and control scalars directly per `D21-10`).
- NEVER trap/panic on out-of-range whole floats (e.g., `1e30`) in Wrike `WrikeValue` coercion, NEVER follow parent symlinks in Wrike file sinks, NEVER ignore port `443` or follow non-GET redirects in Wrike, and NEVER use macOS-only `NWListener` (`D21-11`).
- NEVER emit `"gateway"` in user-facing CLI output, `replyText`, SDL headers, or descriptions (`D12`); retain internal wire keys (`notionGateway` JSON selector key, `NOTION_GATEWAY_SERVER_TOKEN`, `WRIKE_GATEWAY_*`, `riela/*` workflow IDs) strictly at the non-user-facing compatibility boundary.

---

## 2. Deliverables and Crate Specifications

### Task 1: Notion (`crates/plugins/notion/`)

- **Crates** (`unsafe_code = "forbid"`):
  - `noko-plugin-notion-core`: `NotionRole` (`Reader | Writer`), full names-only catalog (10 queries, 13 mutations, `isDestructive` on `archivePage`/`deleteBlock`), `NotionVersion = "2026-03-11"`, `BaseURL = "https://api.notion.com/v1/"`, `MaxJSONBody = 500_000`, `MaxTransferBytes = 20 MiB`, `MaxInputBytes = 32 MiB`, `RefuseRedirects` transport with `noko-httpx` `DispatchTracker` (`DefaultMaxBodyBytes = 16 MiB`, cap `20 MiB`, `Retry-After` integer `0..=86400`), scalar-level `SafeFilename` (`D21-10`), `ImageContentType` magic-number verifier, `TrustedFileURL` HTTPS allowlist, single canonical `[notionDiagnostics ...]` suffix formatter, sorted unknown-arg diagnostics, and `NotionFailureClassifier` (positive-evidence `notDispatched`/`rejected`/`unknown`; mutation retries ONLY on `rejected` + `{429, 409, rate_limited, conflict_error}`).
  - `noko-plugin-notion-read` (`core` only): 10 read query builders/resolvers, `DownloadBlockImage`, `DownloadBlockFile` (bytes metadata + `sha256` hex), `FindChildPage` (bounded 100 pages x 100 blocks).
  - `noko-plugin-notion-write` (`core, read`):
    - 13 write mutation builders/resolvers, `CreateFileUpload`/`SendFileUpload`, `CreateAttachmentUpload`/`SendAttachmentUpload` (UUID + status verification), `EnsurePagePath` (1..=10 titles, each `<= 2000` chars, content on new leaf only).
    - **Confined upload root validator** shared identically by `uploadLocalFile` and `publishPage`:
      - Reads host-injected `NOKO_WORKFLOW_WORKING_DIR`, optional `NOKO_ARTIFACT_DIR`, and optional `NOKO_PLUGIN_ALLOWED_READ_ROOTS` (or operator `--working-dir` / `--allow-read-root` in standalone mode); fails closed (`policy_blocked`) if workflow mode lacks absolute `NOKO_WORKFLOW_WORKING_DIR`.
      - Resolves relative paths strictly against `NOKO_WORKFLOW_WORKING_DIR` (never `NOKO_PLUGIN_ROOT` cwd).
      - Validates every `config.localFileRoots` entry is contained within `host_authorized_roots` via `noko-fsafe` canonical containment; rejects any outside/escaping root (`policy_blocked`) before I/O.
      - Enforces non-empty regular file `<= 20 MiB` strictly inside effective authorized roots.
    - **`uploadLocalFile` & `publishPage` legacy writer dispatch**:
      - Intercepts version-1 `config.operation == "uploadLocalFile"` and `"publishPage"` before GraphQL; forbids mixing with `queryTemplate`/`variablesTemplate`/`selection`/`select`/`command`/`argsTemplate` (`policy_blocked` exit 2).
      - `publishPage`: rejects `markdown` and unknown keys; supports append (`pageId`) and create (`parentId` + `title` + optional `path`); honors `allowLocalFileAttachments` (default `false` -> fallback paragraph `"local file attachments are disabled"`); up to 3 concurrent local uploads with deterministic sorted order; UTF-16 `<= 2000`-unit `rich_text` splitting and 100-item overflow; `notionBlockChunks` simultaneous caps (`<= 100` top-level blocks, `<= 900` nested blocks, `<= 399_488` UTF-8 bytes); `stripDeepNotionChildren` FIFO deferral (depth `>= 3`, `table` rows `> 100`, oversized `column`, nested `column_list` `childDepth >= 2`, nested `table` `childDepth >= 3`, oversized subtrees); non-retryable partial-write disposition (`non_idempotent_succeeded = true` -> `is_retryable = false`, `retry_after = None`, `effect_outcome = Unknown`, structured incomplete JSON).
  - `noko-plugin-notion-cli` (`core` only): Resource/command CLI (`{ok, data}`), `graphql` (`{data, errors, extensions}`), and hardened loopback `serve [--port 8787]` (`127.0.0.1` `tokio::net::TcpListener`, HTTP/1.1 `POST /graphql`, `Content-Length` required, `Transfer-Encoding` rejected, headers `<= 16 KiB`, duplicate headers rejected, `Host` loopback-only, `Origin` -> `403`, optional bearer `NOTION_GATEWAY_SERVER_TOKEN` -> `401`, `Connection: close`, `Cache-Control: no-store`, max 16 connections, 120s timeout).
- **Manifest & Binaries**:
  - `crates/plugins/notion/noko-plugin.toml`: `read` -> `noko-notion-reader`, `write` & `publish-blocks` -> `noko-notion-writer` (`host_scopes = []`, canonical `noko/notion-*` + legacy `riela/notion-gateway-{read,write}`).
  - `bins/noko-notion-{reader,writer}/`: `reader` forbids `write`.

### Task 2: Wrike (`crates/plugins/wrike/`)

- **Crates** (`unsafe_code = "forbid"`):
  - `noko-plugin-wrike-core`: 11 error codes, 7 exit codes (`0, 2, 3, 4, 5, 6, 70`) with `highest_severity` lattice, `Secret` (`zeroize`), `WrikeValue` (checked `i64` coercion rejecting out-of-range floats with `VALIDATION_ERROR` per `D21-11`), `WrikeIdentifier`, declarative `Definition`/`Registry` (`reader < writer < admin`), 11 argument binding kinds, `HostPolicy` (`www.wrike.com`, `app-eu.wrike.com`, `app-us2.wrike.com`, HTTPS port `443`, `/api/v4`; strict same-origin port match; non-GET `RefuseRedirects` per `D21-11`), `RetryPolicy` (max 3 attempts, 0.5s base, 8s cap, 30s elapsed, deterministic 20% jitter, single uncounted `401` refresh, empty non-GET retry-safe set), `noko-fsafe` `CreateExclusive` complete-or-absent symlink-refusing file sink (`D21-11`), GraphQL subset (`<= 64 KiB`, `<= 10` roots, `<= 8` depth), SDL printer, executor/projector, SDK facade, 5-env-var auth (`WRIKE_GATEWAY_*`) + `noko-kinko` record store (`WRIKE_GATEWAY_OAUTH_<FINGERPRINT>_<HOST>`, stdin-only, 15s timeout, 1 MiB cap), and portable `tokio::net::TcpListener` loopback callback (`127.0.0.1`, resume-once guard).
  - `noko-plugin-wrike-read` (`core`): 33 query capabilities across 14 resource domains + typed read client (supports specialist 10-page read-only correlation reconciliation contract).
  - `noko-plugin-wrike-write` (`core, read`): 27 create/update mutations + typed write client (supports specialist `[noko-correlation:<eventId>]`/`[riela-correlation:<eventId>]` markers).
  - `noko-plugin-wrike-admin` (`core, read, write`): 9 delete mutations with `DeletionConfirmation` (`responseIdentifier` / `validatedRequestIdentifierOnEmptyData`) + typed admin client.
  - `noko-plugin-wrike-cli` (`core`): Argv parser (19 forbidden flags), `graphql query|query-file|schema|search|operation`, `auth oauth2|status|logout`, composition root separating CLI vs facade `kinko` resolution.
- **Manifest & Binaries**:
  - `crates/plugins/wrike/noko-plugin.toml`: `read`/`write`/`admin` pinned to `noko-wrike-{reader,writer,admin}` (`host_scopes = []`, canonical `noko/wrike-*` + legacy `riela/wrike-gateway-*`).
  - `bins/noko-wrike-{reader,writer,admin}/`: `reader` forbids `write, admin`; `writer` forbids `admin`.

---

## 3. Invariants and Required Test Cases

- **Notion (`NotionTier.lean`, `D21-10`)**:
  - `noko-notion-reader` invoked with mutation, `publishPage`, or `uploadLocalFile` -> `CAPABILITY_DENIED`, 0 network calls.
  - Mutation transport failure with `Outcome::Unknown` -> `retryable = false`, `outcome = Unknown`; `rejected` + `429`/`409` -> retryable within `Retry-After <= 86400`.
  - `uploadLocalFile` and `publishPage` relative path while cwd is `NOKO_PLUGIN_ROOT` -> resolves strictly against `NOKO_WORKFLOW_WORKING_DIR`.
  - `config.localFileRoots` containing path outside `host_authorized_roots` or escaping symlink -> `policy_blocked`, 0 reads, 0 network calls.
  - File `> 20 MiB`, empty file, or directory -> `policy_blocked`, 0 uploads.
  - `publishPage` failure after `createPage` succeeded -> `is_retryable = false`, `retry_after = None`, `effect_outcome = Unknown`, structured incomplete JSON carrying `pageId`.
  - `publishPage` blocks exceeding 100 top-level / 900 nested / 399,488 bytes or depth `>= 3` -> chunked and deferred via FIFO queue cleanly.
  - `SafeFilename` with `"a/\u{0301}b"`, `"a\\b"`, or `"\0"` -> rejected; nested `ensurePagePath` rate-limit -> exactly one `[notionDiagnostics ...]` suffix.
  - Loopback `serve`: `Origin` header -> `403`; non-loopback `Host` -> rejected; `Transfer-Encoding: chunked` -> `400`; bad bearer token -> `401`.
- **Wrike (`WrikeTier.lean`, `D21-11`)**:
  - Whole float `1e30` in `WrikeValue` coercion -> `VALIDATION_ERROR` (no panic/trap).
  - File download destination through symlinked parent -> refused by `noko-fsafe`, 0 bytes written.
  - Non-GET redirect, non-443 port redirect (`https://www.wrike.com:8443`), or unlisted host -> refused; cross-host GET redirect between allowlisted hosts -> strips `Authorization`.
  - Second `401` (`did_refresh = true`) -> terminal auth failure, 0 retries; non-GET `500` -> `outcomeUnknown`, 0 retries.
  - Specialist reconciliation with truncated 10-page scan, repeated cursor, or `matches != 1` -> never promotes uncertain write to `delivered`.
  - `highest_severity([]) == 0` and `highest_severity(xs) >= x` for every `x ∈ xs`.

---

## 4. Verification Commands and Completion Criteria

Executed only after the global D17 & D21 gate is satisfied:

1. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-notion-core -p noko-plugin-notion-read -p noko-plugin-notion-write -p noko-plugin-notion-cli -p noko-plugin-wrike-core -p noko-plugin-wrike-read -p noko-plugin-wrike-write -p noko-plugin-wrike-admin -p noko-plugin-wrike-cli` -> exits `0`.
2. `CARGO_TERM_QUIET=true cargo clippy --all-targets -- -D warnings` (scoped to Notion and Wrike packages) -> exits `0`.
3. `CARGO_TERM_QUIET=true cargo nextest run -p noko-archtest -p noko-release-units` -> confirms D19 tier isolation across all 5 binaries, D20 loose coupling, and `noko-plugin.toml` manifest validity.

### Completion Criteria

- [ ] Global D17 & D21 prerequisites satisfied (including `NotionTier.lean` and `WrikeTier.lean`)
- [ ] All 2 plugin packages, 5 tier-isolated binaries, and 2 `noko-plugin.toml` manifests implemented at 100% capability parity (including Notion `publishPage`/`uploadLocalFile`/`serve` and Wrike specialist tracker interop) on macOS and Linux
- [ ] All D21-10 and D21-11 remediations verified; zero `"gateway"` wording in user-facing output

---

## 5. Progress Log

### Session: 2026-11-28 (Wave 3 Planning)
**Tasks Completed**: Plan authored against accepted `design-docs/specs/design-plugins-google-productivity.md`.
**Blockers**: Rust implementation gated by Global D17 & D21 Prerequisite.

## Related Plans

- **Governed By**: `w3-lean-productivity-notion-wrike.md` (`NotionTier.lean`, `WrikeTier.lean`)
- **Siblings**: `p3-plugin-gmail.md`, `p3-plugin-ganalytics-gdocs-gcal.md`, `p3-plugin-gmarketing-gservice.md`, `p3-plugin-ocr-youtube.md`
