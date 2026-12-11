# IMPL-03B-CONT Wave 2: Apple Notes, Mail & Clock Domains

**Plan ID**: `p3b-13d-apple-notes-mail-clock`
**Status**: Ready
**Parent Plan**: `impl-plans/active/p3b-13-apple-macos.md`
**Depends On**: `["p3b-13a-apple-foundation"]`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§6.2)

---

## 1. Intent, Context, and Non-Goals

Implement the three OSA/SQLite-backed Apple domain crates: `crates/plugins/apple/notes`, `crates/plugins/apple/mail`, and `crates/plugins/apple/clock`.

**Non-Goals**:
- Do NOT open live `~/Library/Mail/V*/MailData/Envelope Index` directly or invoke live `/usr/bin/osascript` in automated tests (use temp SQLite snapshots + injected fake `OsaRunner`).
- Do NOT edit `Cargo.toml` or `Cargo.lock`.
- Keep every Rust source file strictly under 1,000 lines and inherit workspace `unsafe_code = "forbid"`.

### Write Ownership

- **writePaths**: `crates/plugins/apple/notes/src`, `crates/plugins/apple/notes/tests`, `crates/plugins/apple/mail/src`, `crates/plugins/apple/mail/tests`, `crates/plugins/apple/clock/src`, `crates/plugins/apple/clock/tests`, `impl-plans/active/p3b-13d-apple-notes-mail-clock.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/plugins/apple/osa/src/lib.rs:frame_write_script` and `crates/foundation/noko-sqlitex/src/lib.rs:Database`.

1. **`crates/plugins/apple/notes/src/` (`noko-plugin-apple-notes`)**:
   - All 16 embedded JXA templates (`accounts`, `folders`, batched metadata hydration, note get, body search with snippet extraction, attachment export/materialization via `CacheStore`, create/replace/move/delete folders, attachments, and notes).
   - Every mutating JXA template wraps its write with `frame_write_script` (`appleGatewayWillWrite()`) and executes through `noko_plugin_apple_writeretry::execute_write_with_retry`.
   - Domain toggle `config.domains.notes` enforced fail-closed (`ErrorCode::DomainDisabled`).
2. **`crates/plugins/apple/mail/src/` (`noko-plugin-apple-mail`)**:
   - Read-only `noko-sqlitex` queries over snapshotted `Envelope Index` (`snapshot_sqlite_db` from `filestore`, mapping missing/permission errors cleanly to `ErrorCode::MailStoreNotFound` / `FullDiskAccessRequired`).
   - `MailboxUrlParser` (decoding `imap://`, `ews://`, `local://` mailbox URLs), `.emlx` length-prefix parser, tolerant MIME multipart/header/transfer-encoding parser (base64, quoted-printable, IANA charset decoding to UTF-8), SHA-256 stable message/attachment IDs (`ring::digest::SHA256`), attachment materializer via `CacheStore`.
   - JXA writes (`setRead`, `setFlagged`, `move`, `delete`) framed with `appleGatewayWillWrite()` and executed via `execute_write_with_retry`.
3. **`crates/plugins/apple/clock/src/` (`noko-plugin-apple-clock`)**:
   - Embedded JXA UI-scripting templates for `alarms`, `create`, `toggle`, `update`, and `delete`.
   - Strict ambiguous-label rejection (`ErrorCode::AmbiguousTarget`) when multiple alarms match a label selector.
   - All mutating JXA calls framed with `appleGatewayWillWrite()` and executed via `execute_write_with_retry`.

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Never interpolate untrusted user strings raw into JXA source (pass via JSON-serialized literal escaping). Never open live Mail SQLite DBs without snapshotting first. Reject ambiguous Clock alarm labels instead of mutating the first match.
- **Required Tests**:
  - `notes`: verifies all 16 JXA template builders escape quotes/newlines safely; fake `OsaRunner` returning pre-marker `-600` retries once and succeeds, while post-marker failure stops with `writeOutcome: "unknown"`.
  - `mail`: temp SQLite `Envelope Index` snapshot read query succeeds; missing DB -> `MailStoreNotFound`; `MailboxUrlParser`, `.emlx` parser, tolerant MIME multipart/base64/quoted-printable decoder, and deterministic SHA-256 IDs pass unit tests; JXA `setRead`/`move`/`delete` route through `execute_write_with_retry`.
  - `clock`: `alarms` list + `create`/`toggle`/`update`/`delete` via fake `OsaRunner`; duplicate label returns `ErrorCode::AmbiguousTarget` without executing mutation.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-apple-notes -p noko-plugin-apple-mail -p noko-plugin-apple-clock -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-apple-notes -p noko-plugin-apple-mail -p noko-plugin-apple-clock --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-apple-notes -p noko-plugin-apple-mail -p noko-plugin-apple-clock --locked` -> exit 0.

- [ ] `notes` (16 templates), `mail` (SQLite snapshot, `.emlx`, MIME, SHA-256 IDs, JXA writes), and `clock` (ambiguous-label rejection) implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [ ] All offline fake-runner and snapshot tests pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B-CONT` Wave 2.

### Session: 2026-12-03
- **Status**: In progress; Notes, Mail, and Clock domain implementations and fake-runner tests added.
- **Notes**: Notes mutations use opaque framed scripts and conservative retry; Mail uses caller-supplied snapshot paths, MIME parsing and cache materialization; Clock rejects ambiguous label selectors before mutation.
- **Remaining**: Consolidated verification and review. The shared snapshot helper does not preserve underlying I/O errors, so permission errors after initial source preflight cannot be classified precisely. Live application UI behavior has not been validated.
- **Verification**: Format, strict Clippy, 10 domain tests, 28 architecture tests, hygiene and freshness passed. Release build and fresh-binary smoke passed after the concurrently edited Notifications modules became available. See `target/IMPL-07/evidence/P11-PLUG-APPLE-NMC/summary.md`.

### Session: 2026-12-03 (review repair)
- **Status**: Repaired both blocking Mail parsing findings.
- **Notes**: RFC 2047 delimiters are located after the encoding field; mailbox URL percent decoding preserves raw ampersands and plus signs. Regression cases cover Q and B encoded UTF-8 and mailbox escape variants.
- **Remaining**: Snapshot error classification after preflight, snapshot retention, charset fallback reporting, and live application behavior remain subject to the review limitations. Verification evidence is in `target/IMPL-07/evidence/P11-PLUG-APPLE-NMC/`.

### Session: 2026-12-03 (second review repair)
- **Status**: Repaired mailbox-scoped Mail writes and batched Notes metadata hydration.
- **Notes**: Mail resolves source and move destination mailbox specifiers with JSON-encoded account and path values before the write marker. Notes retrieves metadata through collection property getters and reads each body once during search. Fake-runner tests cover mailbox schemes, escaping, and the bulk getter shape.
- **Remaining**: Live application behavior and the non-blocking review limitations remain unverified or outstanding. Consolidated verification is recorded under `target/IMPL-07/evidence/P11-PLUG-APPLE-NMC/`.
