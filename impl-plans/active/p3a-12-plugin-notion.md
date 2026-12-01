# IMPL-03A Wave 3G: Official Plugin — Notion (4 Libs, 2 Tier Binaries, Manifest)

**Plan ID**: `p3a-12-plugin-notion`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-notion-wrike.md`
**Depends On**: `p3a-02-workspace-plugin-scaffold`
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md` (§§1, 4.1, 5 `D21-10`, 6.2); `formal/NokoSpec/Plugins/Productivity/NotionTier.lean`

---

## 1. Intent, Context, and Ownership

Implement the cross-platform Rust-native **Notion** official plugin under `crates/plugins/notion/` (4 library crates + `noko-plugin.toml`) and its 2 compile-time tier-isolated CLI binaries (`bins/noko-notion-{reader,writer}/`), including version-1 legacy `uploadLocalFile` & `publishPage` interception with host-authorized confined `localFileRoots`, depth deferral/chunking, non-retryable partial-write disposition, scalar-level `SafeFilename` (`D21-10`), and hardened loopback HTTP/1.1 `serve`.

### Write Ownership

- **writePaths**: `crates/plugins/notion/noko-plugin.toml`, `crates/plugins/notion/core/src`, `crates/plugins/notion/core/tests`, `crates/plugins/notion/read/src`, `crates/plugins/notion/read/tests`, `crates/plugins/notion/write/src`, `crates/plugins/notion/write/tests`, `crates/plugins/notion/cli/src`, `crates/plugins/notion/cli/tests`, `bins/noko-notion-reader/src`, `bins/noko-notion-writer/src`, `impl-plans/active/p3a-12-plugin-notion.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, any crate `Cargo.toml`, `crates/sdk/*`, `crates/foundation/*`, `crates/tooling/*`, or sibling `crates/plugins/*`.
- Do NOT link `noko-plugin-notion-write` into `bins/noko-notion-reader`.
- Do NOT use `unsafe`, `std::env::var*` in library crates, or `"gateway"` in user-facing help, `replyText`, SDL headers, errors, or manifest descriptions (`D12`; retain internal wire keys `notionGateway`, `NOTION_GATEWAY_SERVER_TOKEN`, `riela/notion-gateway-*` strictly at the adapter boundary).
- Keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Positive-evidence HTTP dispatch & redirect refusal: `crates/foundation/noko-httpx/src/{client.rs, dispatch.rs:DispatchFailure, stage.rs:Outcome, retry_after.rs}`.
- Symlink-resolved containment: `crates/foundation/noko-fsafe/src/lib.rs`.
- Formal invariants: `formal/NokoSpec/Plugins/Productivity/NotionTier.lean`.

---

## 3. Deliverables and Contracts

1. **`noko-plugin-notion-core`** (`crates/plugins/notion/core/src/`):
   - `NotionRole { Reader, Writer }`, full names-only catalog (10 queries, 13 mutations, `is_destructive` on `archivePage`/`deleteBlock`), `NOTION_VERSION = "2026-03-11"`, `BASE_URL = "https://api.notion.com/v1/"`, `MAX_JSON_BODY = 500_000`, `MAX_TRANSFER_BYTES = 20 MiB`, `MAX_INPUT_BYTES = 32 MiB`, `RefuseRedirects` transport (`DEFAULT_MAX_BODY_BYTES = 16 MiB`, cap `20 MiB`, `Retry-After` `0..=86400`).
   - Scalar-level `safe_filename` (`D21-10`: rejects `/`, `\`, NUL, and ASCII control scalars directly regardless of surrounding Unicode combining marks), `image_content_type` magic-number verifier, `trusted_file_url` HTTPS allowlist, single non-duplicated `[notionDiagnostics ...]` suffix formatter, deterministically sorted unknown-arg diagnostics, and `classify_notion_failure` (positive-evidence `NotDispatched`/`Rejected`/`Unknown`; mutation retries ONLY on `Rejected` + `{429, 409, rate_limited, conflict_error}`).
2. **`noko-plugin-notion-read`** (`core` only): 10 read query builders/resolvers, `download_block_image`, `download_block_file` (bytes metadata + `ring::digest::SHA256` hex), `find_child_page` (bounded 100 pages x 100 blocks).
3. **`noko-plugin-notion-write`** (`core, read`):
   - 13 write mutation builders/resolvers, `create_file_upload`/`send_file_upload`, `create_attachment_upload`/`send_attachment_upload` (UUID & status check), `ensure_page_path` (1..=10 titles, each `<= 2000` chars, content on new leaf only).
   - **Host-authorized confined upload root validator** shared by `uploadLocalFile` and `publishPage`:
     - Reads `NOKO_WORKFLOW_WORKING_DIR`, optional `NOKO_ARTIFACT_DIR`, optional `NOKO_PLUGIN_ALLOWED_READ_ROOTS` from injected `EnvMap` (or CLI `--working-dir`/`--allow-read-root` in standalone mode); fails closed (`policy_blocked`) if workflow mode lacks absolute `NOKO_WORKFLOW_WORKING_DIR` (NEVER falling back to `NOKO_PLUGIN_ROOT` cwd).
     - Resolves relative paths strictly against `NOKO_WORKFLOW_WORKING_DIR`.
     - Validates every `config.localFileRoots` entry is contained within `host_authorized_roots` via `noko-fsafe` canonical containment; rejects any outside/escaping root (`policy_blocked`) before I/O.
     - Enforces non-empty regular file `<= 20 MiB` strictly inside effective authorized roots.
   - **Legacy `uploadLocalFile` & `publishPage` dispatch** (intercepted before GraphQL; forbids mixing with `queryTemplate`/`variablesTemplate`/`selection`/`select`/`command`/`argsTemplate` -> `policy_blocked` exit 2):
     - `publishPage`: rejects `markdown` and unknown keys; supports append (`pageId`) and create (`parentId` + `title` + optional `path`); honors `allowLocalFileAttachments` (default `false` -> fallback paragraph `"local file attachments are disabled"`); up to 3 concurrent local uploads with deterministic sorted result order; UTF-16 `<= 2000`-unit `rich_text` splitting & 100-item overflow; `notion_block_chunks` enforcing simultaneous caps (`<= 100` top-level blocks, `<= 900` nested blocks, `<= 399_488` UTF-8 bytes); `strip_deep_notion_children` FIFO deferral (depth `>= 3`, `table` rows `> 100`, oversized `column`, nested `column_list` `childDepth >= 2`, nested `table` `childDepth >= 3`, oversized subtrees); non-retryable partial-write disposition (`non_idempotent_succeeded == true` -> `is_retryable = false`, `retry_after = None`, `effect_outcome = Unknown`, returning structured `publishPage incomplete: <json>` carrying `pageId`).
4. **`noko-plugin-notion-cli` & 2 Thin Binaries**:
   - Resource/command CLI (`{ok, data}`), `graphql` (`{data, errors, extensions}`), and hardened loopback `serve [--port 8787]` (`127.0.0.1` `tokio::net::TcpListener`, HTTP/1.1 `POST /graphql`, `Content-Length` required, `Transfer-Encoding` rejected `400`, headers `<= 16 KiB`, duplicate headers rejected, loopback-only `Host`, `Origin` -> `403`, optional bearer `NOTION_GATEWAY_SERVER_TOKEN` -> `401`, `Connection: close`, `Cache-Control: no-store`, max 16 connections, 120s timeout).
   - `bins/noko-notion-{reader,writer}/src/main.rs`.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - NEVER resolve relative `uploadLocalFile` / `publishPage` paths against process cwd (`NOKO_PLUGIN_ROOT`) in workflow mode; resolve strictly against `NOKO_WORKFLOW_WORKING_DIR`.
  - Split `write` into focused modules (`mutations.rs`, `uploads.rs`, `confined_roots.rs`, `publish_page.rs`, `chunking.rs`) so every file stays strictly `< 1000` lines!
- **Test Cases (input -> expected)**:
  - `noko-notion-reader` invoked with mutation, `publishPage`, or `uploadLocalFile` -> `CAPABILITY_DENIED`, 0 network calls.
  - Mutation transport failure with `Outcome::Unknown` -> `retryable = false`, `outcome = Unknown`; `Rejected` + `429`/`409` -> retryable within `Retry-After <= 86400`.
  - Relative path while cwd is `NOKO_PLUGIN_ROOT` -> resolves against `NOKO_WORKFLOW_WORKING_DIR`; `config.localFileRoots` outside `host_authorized_roots` or escaping symlink -> `policy_blocked`, 0 reads/uploads; empty file, dir, or `> 20 MiB` -> `policy_blocked`.
  - `publishPage` failing after `createPage` succeeded -> `is_retryable = false`, `retry_after = None`, `effect_outcome = Unknown`, structured incomplete JSON carrying `pageId`.
  - `publishPage` blocks exceeding 100 top-level / 900 nested / 399,488 bytes or depth `>= 3` -> chunked and deferred via FIFO queue.
  - `safe_filename("a/\u{0301}b")`, `"a\\b"`, `"\0"` -> rejected; nested `ensurePagePath` rate limit -> exactly one `[notionDiagnostics ...]` suffix.
  - Loopback `serve`: `Origin` -> `403`; non-loopback `Host` -> rejected; `Transfer-Encoding: chunked` -> `400`; bad bearer -> `401`.
  - Both binaries `--help`/`--version`/`replyText` -> zero `"gateway"` substrings.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-notion-core -p noko-plugin-notion-read -p noko-plugin-notion-write -p noko-plugin-notion-cli -p noko-notion-reader -p noko-notion-writer -- --check`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-notion-core -p noko-plugin-notion-read -p noko-plugin-notion-write -p noko-plugin-notion-cli -p noko-notion-reader -p noko-notion-writer --all-targets --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-notion-core -p noko-plugin-notion-read -p noko-plugin-notion-write -p noko-plugin-notion-cli -p noko-notion-reader -p noko-notion-writer --locked`

### Completion Criteria

- [ ] All 4 Notion library crates, 2 tier binaries, and `noko-plugin.toml` implemented and tested offline `--locked`.
- [ ] D21-10, NotionTier, confined upload roots, loopback `serve`, D12, EnvMap isolation, and `< 1000`-line limits verified; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Planning)
- **Status**: Ready for Wave 3 execution after `p3a-02`.

### Session: 2026-11-29 (Step 6 Implementation, partial)
- Added core operation catalog, filename and failure classification helpers, confined upload-root validation, and publish chunking helpers.
- Focused core and write tests passed (8 tests); helpers are not yet connected to provider dispatch.
- Remaining: read and mutation resolvers, upload and publish integration, partial-write handling, CLI and tier binaries, hardened server, and full acceptance verification.

### Session: 2026-11-29 (Step 6 continuation 1, partial)
- Added fixed-origin transport, read request planning and composite read helpers, direct mutation dispatch, upload and legacy validation, page-path helpers, and an initial loopback CLI and tier adapters.
- Remaining: complete legacy upload and publish orchestration, deferred block IDs and rich-text overflow, connect composite read operations, and complete CLI and GraphQL behavior and behavioral verification.

### Session: 2026-11-29 (Step 6 continuation 2, partial)
- Connected legacy workflow dispatch, confined uploads, publish paths and deferred children, attachment processing, rich-text splitting, composite reads, and standalone root flags.
- Remaining: complete GraphQL projection, multiple root fields, complex literals, template rendering and workflow response envelope; verify complete upload and publish behavior end to end offline.

### Session: 2026-12-01 (Notion external API wire coverage)
- Added confined synthetic loopback coverage for real mutation construction and host-authorized asynchronous multipart upload, including request headers and bytes, provider status, response limits, redaction, redirects, and dispatch counts. Test-only routing retains the production origin checks.
- Added native download resolver wire coverage for credential-free bytes, metadata, query preservation, redirects, and transfer limits. Full read resolver orchestration and separate binary process coverage remain open; live read smoke remains opt-in and was not run.
- Locked offline loopback tests passed 36 tests with one live smoke skipped; strict read/write all-target Clippy and scoped formatting checks passed. Complete exit-0 logs: `target/notion-wire-verification/final-tests.log`, `target/notion-wire-verification/final-clippy.log`, and `target/notion-wire-verification/final-fmt.log`.
