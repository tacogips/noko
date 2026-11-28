# IMPL-03A Wave 2: Workspace Wiring, Plugin Manifests & 88-Crate Scaffold

**Plan ID**: `p3a-02-workspace-plugin-scaffold`
**Status**: In Progress
**Depends On**: `p3a-01a-units-and-release-units`, `p3a-01b-archtest-boundaries`
**Design Reference**: `design-docs/specs/architecture.md` (§§2, 3.2, 3.4, 3.8, 7.1); `design-docs/specs/command.md` (§5); `design-docs/specs/design-plugins-google-productivity.md` (§§1.1–1.4, 2, 3, 4, 8.7–8.8)

---

## 1. Intent, Context, and Ownership

Pre-scaffold all 10 Google & Productivity official plugins (10 final `noko-plugin.toml` manifests, 52 internal library subcrates under `crates/plugins/<plugin>/<subcrate>/`, and 36 thin tier-isolated binaries under `bins/noko-*/`), add workspace-pinned `base64`/`ring`/`zeroize` to `crates/sdk/noko-google-auth/Cargo.toml`, wire `"crates/plugins/*/*"` and `"bins/*"` into root `Cargo.toml` (`members` and `default-members`), and freeze `Cargo.lock` strictly offline (`CARGO_NET_OFFLINE=true`). Freezing every `Cargo.toml` and `Cargo.lock` in Wave 2 enables Waves 3–4 (11 plans) to execute with 100% disjoint `writePaths` and strict `--locked` offline verification.

### Write Ownership

- **writePaths**: `Cargo.toml`, `Cargo.lock`, `crates/sdk/noko-google-auth/Cargo.toml`, `crates/plugins`, `bins`, `impl-plans/active/p3a-02-workspace-plugin-scaffold.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT implement plugin domain business logic or `Rs256Signer`/`OAuthClient` bodies here; create only final `Cargo.toml` manifests, final `noko-plugin.toml` manifests, minimal compiling `src/lib.rs` stubs, and minimal compiling `src/main.rs` stubs (`fn main() {}` or `--version` stub with D12-clean text).
- Do NOT alter `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, `[workspace.package]`, `[workspace.lints]`, or root `[package]` (`noko`) in `Cargo.toml`.
- Do NOT add uncached third-party crates (`clap`, `hex`, `sha2`, `hmac`, `rsa`, `pkcs8`, `unicode-segmentation`, `async-graphql`) or fetch from the network; use ONLY crates already locked in root `Cargo.toml` `[workspace.dependencies]` and `Cargo.lock`.
- Do NOT create non-crate subdirectories directly under `crates/plugins/<plugin>/` (only `noko-plugin.toml` + Cargo subcrate directories).
- Do NOT edit `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, `packaging/homebrew/units.toml`, or `crates/tooling/*`.

---

## 2. Repository Patterns to Follow

- Wave 1 scaffold precedent: `impl-plans/active/p1-01-workspace-sdk-scaffold.md`.
- Workspace crate manifest inheritance: `crates/sdk/noko-google-auth/Cargo.toml`, `crates/foundation/noko-httpx/Cargo.toml`.
- Release catalog & tier forbids source of truth: `packaging/homebrew/units.toml`.

---

## 3. Deliverables and Contracts

### 3.1 `crates/sdk/noko-google-auth/Cargo.toml`

Add ONLY already-locked workspace dependencies needed by Wave 3 `p3a-03-google-auth-extensions`:
- `base64 = { workspace = true }`
- `ring = { workspace = true }`
- `zeroize = { workspace = true }`
(plus `rcgen` is NOT needed; `ring` + `base64` + `zeroize` + existing `wiremock`/`tempfile`/`proptest` cover all tests).

### 3.2 Root `Cargo.toml` and Offline `Cargo.lock`

- Update `[workspace] members` to:
  `["crates/foundation/*", "crates/sdk/*", "crates/tooling/*", "crates/plugins/*/*", "bins/*"]`
- Add all 52 `crates/plugins/<plugin>/<subcrate>` and all 36 `bins/noko-*` paths to `[workspace] default-members` while preserving all existing entries and preserving `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, `[workspace.package]`, `[workspace.lints]`, and `[package]` verbatim.
- Update `Cargo.lock` strictly offline (`CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check --workspace --all-targets`).

### 3.3 All 10 `crates/plugins/<plugin>/noko-plugin.toml` Manifests

Every manifest uses `herdr`-style declarative fields (`id`, `name`, `version = "0.1.0"`, `min_noko_version = "0.1.0"`, `description` [D12-clean, zero `"gateway"`], `platforms = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]`, and `[[actions]]` entries with `name`, `executable`, `workflow_ids`, `host_scopes`) matching `design-plugins-google-productivity.md` §1.4 verbatim:
1. `gmail`: `read` -> `noko-gmail-reader` (`["noko/gmail-read", "riela/gmail-gateway-read", "riela/gmail-gateway-reader"]`, `host_scopes = []`); `draft` -> `noko-gmail-draft` (`["noko/gmail-draft", "riela/gmail-gateway-draft"]`); `send` -> `noko-gmail-sender` (`["noko/gmail-send", "riela/gmail-gateway-sender"]`); `threads` -> `noko-gmail-threads` (`["noko/gmail-threads"]`); `message-box` -> `noko-gmail-message-box` (`["noko/gmail-message-box"]`); `collect` -> `noko-gmail-reader` (`["noko/gmail-collect", "riela/gmail-collect"]`); `digest` -> `noko-gmail-reader` (`["noko/gmail-digest", "riela/gmail-digest"]`, `host_scopes = ["kv:read", "kv:write"]`).
2. `google-analytics`: `read`/`write`/`admin` -> `noko-google-analytics-{reader,writer,admin}` with `noko/google-analytics-*` and `riela/google-analytics-gateway-*`.
3. `google-documents`: `docs-read`/`docs-write`/`sheet-read`/`sheet-write`/`drive-read`/`drive-write` -> `noko-google-{docs,sheet,drive}-{reader,writer}` with `noko/google-*` and `riela/google-*-gateway-*`.
4. `google-calendar`: `read`/`write` -> `noko-google-calendar-{reader,writer}` with `noko/google-calendar-{read,write}`.
5. `google-marketing`: `read`/`write`/`delete`/`admin` -> `noko-google-marketing-{reader,writer,deleter,admin}` with `noko/google-marketing-{read,write,delete,admin}`.
6. `google-service`: `read`/`write`/`delete`/`admin`/`auth` -> `noko-google-service-{reader,writer,deleter,admin,auth}` with `noko/google-service-*` plus `riela/google-service-gateway-{read,write}`.
7. `google-document-ocr`: `read` -> `noko-google-document-ocr-reader` (`["noko/google-document-ocr-read"]`); `write` -> `noko-google-document-ocr-writer` (`["noko/google-document-ocr-write"]`); `delete` -> `noko-google-document-ocr-deleter` (`["noko/google-document-ocr-delete"]`). NEVER pin `noko-google-document-ocr`.
8. `youtube`: `read` -> `noko-youtube-reader` (`["noko/youtube-read", "riela/youtube-gateway-read"]`); `collect` -> `noko-youtube-reader` (`["noko/youtube-collect", "riela/youtube-collect"]`); `write` -> `noko-youtube` (`["noko/youtube-write"]`).
9. `notion`: `read` -> `noko-notion-reader` (`["noko/notion-read", "riela/notion-gateway-read"]`); `write` -> `noko-notion-writer` (`["noko/notion-write", "riela/notion-gateway-write"]`); `publish-blocks` -> `noko-notion-writer` (`["noko/notion-publish-blocks"]`).
10. `wrike`: `read`/`write`/`admin` -> `noko-wrike-{reader,writer,admin}` with `noko/wrike-*` and `riela/wrike-gateway-*`.

### 3.4 All 52 Library Subcrates & 36 Thin Binaries

Every crate inherits `version/edition/rust-version/license/repository.workspace = true` and `[lints] workspace = true` (`unsafe_code = "forbid"`). Because Wave 2 compiles stubs only and Waves 3–4 forbid editing `Cargo.toml`/`Cargo.lock`, Wave 2 MUST freeze the complete mandatory dependency set in every `Cargo.toml` using ONLY already-locked workspace crates + Layer 0/1 path dependencies + allowed same-plugin tier crates:

- **Mandatory baseline dependencies for ALL 52 library subcrates (`crates/plugins/<plugin>/<subcrate>/Cargo.toml`)**:
  - Workspace `[dependencies]`: `base64`, `bytes`, `chrono`, `http`, `rand_core`, `regex`, `ring`, `serde` (`features = ["derive"]`), `serde_json`, `thiserror`, `tokio` (`features = ["io-util", "macros", "net", "rt", "sync", "time"]`), `tokio-util`, `toml`, `url`, `uuid` (`features = ["v4"]`), `zeroize`.
  - Workspace `[dev-dependencies]`: `proptest`, `tempfile`, `tokio` (`features = ["macros", "rt-multi-thread"]`), `wiremock`.
  - Layer 0/1 path `[dependencies]` (paths `../../../foundation/<crate>` and `../../../sdk/<crate>`):
    - **All 10 plugins (all 52 library subcrates)**: `noko-buildinfo`, `noko-cliargs`, `noko-clock`, `noko-flock`, `noko-fsafe`, `noko-httpx`, `noko-redact`, `noko-retry`, `noko-tool-kit`.
    - **8 Google & YouTube plugins (`gmail`, `google-analytics`, `google-documents`, `google-calendar`, `google-marketing`, `google-service`, `google-document-ocr`, `youtube`)**: additionally include `noko-oauth` and `noko-google-auth`.
    - **Wrike (`wrike`)**: additionally include `noko-oauth`, `noko-kinko`, and `noko-procrun`.
- **Mandatory baseline dependencies for ALL 36 thin binaries (`bins/noko-*/Cargo.toml`)**:
  - Workspace `[dependencies]`: `anyhow`, `tokio` (`features = ["macros", "rt-multi-thread"]`), `tokio-util`.
  - Workspace `[dev-dependencies]`: `tempfile`, `tokio` (`features = ["macros", "rt-multi-thread"]`), `wiremock`.
  - Layer 0/1 path `[dependencies]` (paths `../../crates/foundation/<crate>` and `../../crates/sdk/<crate>`): `noko-buildinfo`, `noko-cliargs`, `noko-clock`, `noko-flock`, `noko-fsafe`, `noko-httpx`, `noko-redact`, `noko-retry`, `noko-tool-kit` (plus `noko-oauth` and `noko-google-auth` for all Google/YouTube binaries; plus `noko-oauth`, `noko-kinko`, and `noko-procrun` for all Wrike binaries), plus strictly that binary's permitted same-plugin library crates below.
- **Exact library-to-library tier DAG AND binary-to-library DAG for all 10 plugins**:
  - `gmail` (`noko-plugin-gmail-{core,read,outbound,draft,send,mailbox,ingest,cli}`):
    - Lib DAG: `core` -> none; `read` -> `core`; `outbound` -> `core, read`; `draft` -> `core, read, outbound`; `send` -> `core, read, outbound, draft`; `mailbox` -> `core, read`; `ingest` -> `core, read`; `cli` -> `core`.
    - Bins (5): `reader` (`core, read, cli`); `draft` (`core, read, outbound, draft, cli`); `sender` (`core, read, outbound, draft, send, cli`); `threads` (`core, read, mailbox, cli`); `message-box` (`core, read, ingest, cli`).
  - `google-analytics` (`noko-plugin-ganalytics-{core,read,write,admin,cli}`):
    - Lib DAG: `core` -> none; `read` -> `core`; `write` -> `core, read`; `admin` -> `core, read, write`; `cli` -> `core`.
    - Bins (3): `reader` (`core, read, cli`); `writer` (`core, read, write, cli`); `admin` (`core, read, write, admin, cli`).
  - `google-documents` (`noko-plugin-gdocs-{core,read,write,cli}`):
    - Lib DAG: `core` -> none; `read` -> `core`; `write` -> `core` ONLY (MUST NOT depend on `read`); `cli` -> `core`.
    - Bins (6, disjoint): `{docs,sheet,drive}-reader` (`core, read, cli`); `{docs,sheet,drive}-writer` (`core, write, cli`).
  - `google-calendar` (`noko-plugin-gcal-{core,read,write,cli}`):
    - Lib DAG: `core` -> none; `read` -> `core`; `write` -> `core, read`; `cli` -> `core`.
    - Bins (2): `reader` (`core, read, cli`); `writer` (`core, read, write, cli`).
  - `google-marketing` (`noko-plugin-gmarketing-{core,read,write,remove,admin,cli}`):
    - Lib DAG: `core` -> none; `read`, `write`, `remove`, `admin`, `cli` -> `core` ONLY (mutually disjoint).
    - Bins (4, disjoint): `reader` (`core, read, cli`); `writer` (`core, write, cli`); `deleter` (`core, remove, cli`); `admin` (`core, admin, cli`).
  - `google-service` (`noko-plugin-gservice-{core,read,write,remove,admin,cli}`):
    - Lib DAG: `core` -> none; `read`, `write`, `remove`, `cli` -> `core` ONLY; `admin` -> `core, read` (forbids `write`, `remove`).
    - Bins (5): `auth` (`core, cli`); `reader` (`core, read, cli`); `writer` (`core, write, cli`); `deleter` (`core, remove, cli`); `admin` (`core, read, admin, cli`).
  - `google-document-ocr` (`noko-plugin-gocr-{core,auth,read,write,delete,cli}`):
    - Lib DAG: `core` -> none; `auth` -> `core`; `read` -> `core, auth`; `write` -> `core, auth, read` (forbids `delete`); `delete` -> `core, auth, read` (forbids `write`); `cli` -> `core, auth`.
    - Bins (4): `reader` (`core, auth, read, cli`); `writer` (`core, auth, read, write, cli`); `deleter` (`core, auth, read, delete, cli`); full `noko-google-document-ocr` (`core, auth, read, write, delete, cli`).
  - `youtube` (`noko-plugin-youtube-{core,read,write,cli}`):
    - Lib DAG: `core` -> none; `read` -> `core`; `write` -> `core, read`; `cli` -> `core`.
    - Bins (2): `reader` (`core, read, cli`); full `noko-youtube` (`core, read, write, cli`).
  - `notion` (`noko-plugin-notion-{core,read,write,cli}`):
    - Lib DAG: `core` -> none; `read` -> `core`; `write` -> `core, read`; `cli` -> `core`.
    - Bins (2): `reader` (`core, read, cli`); `writer` (`core, read, write, cli`).
  - `wrike` (`noko-plugin-wrike-{core,read,write,admin,cli}`):
    - Lib DAG: `core` -> none; `read` -> `core`; `write` -> `core, read`; `admin` -> `core, read, write`; `cli` -> `core`.
    - Bins (3): `reader` (`core, read, cli`); `writer` (`core, read, write, cli`); `admin` (`core, read, write, admin, cli`).

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - `noko-plugin-*-cli` crates MUST NEVER depend on tier execution crates (`read`, `write`, `draft`, `send`, `outbound`, `mailbox`, `ingest`, `remove`, `delete`, `admin`) — only `core` (and `auth` for `noko-plugin-gocr-cli`).
  - `bins/noko-google-{docs,sheet,drive}-writer` MUST NOT depend on `noko-plugin-gdocs-read` (disjoint).
  - Verify `CARGO_NET_OFFLINE=true` succeeds so zero uncached crates enter `Cargo.lock`.
  - Ensure every `noko-plugin.toml` description and every stub binary `--version` output contains zero `"gateway"` substrings.
- **Verification cases (situation -> expected)**:
  - `CARGO_NET_OFFLINE=true cargo check --workspace --all-targets --locked` -> exits `0` across all 88 new packages + existing workspace.
  - `cargo nextest run -p noko-archtest -p noko-release-units --locked` -> passes live workspace tier isolation, sibling-plugin isolation, `validate_present_workspace_catalog`, and `W3-AMEND-01` manifest-binding assertions across all 10 plugins and 36 binaries!

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check --workspace --all-targets --locked`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -- --check`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest -p noko-release-units --locked`

### Completion Criteria

- [x] Root `Cargo.toml` and `Cargo.lock` updated offline with all 52 plugin library crates and 36 binaries while preserving `[profile.dev]` and `[profile.dev.package."*"]`.
- [x] All 10 `noko-plugin.toml` manifests match design §1.4 and pass `noko-release-units` live + `W3-AMEND-01` checks.
- [x] All 4 verification commands exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Planning)
- **Status**: Ready for Wave 2 execution after Wave 1 completes.

### Session: 2026-11-29 (Step 6 Implementation)
- Scaffolded 52 library packages, 36 binary packages, and 10 plugin manifests with the frozen tier dependency graph and W3-AMEND-01 action bindings.
- Updated workspace members, default members, Google auth dependencies, and Cargo.lock offline; preserved development profiles.
- All four required offline verification commands passed; architecture and release-unit nextest: 22 passed, 0 failed. Logs are under `tmp/impl-03a-p3a-plugins-google-productivity/p3a-02-workspace-plugin-scaffold/`.
- Formal review and workflow finalization remain downstream.

### Session: 2026-11-29 (P3A-02-F1 Review Revision)
- Relocated all 52 library packages to the tier directories owned by downstream plans and updated workspace, sibling, and binary dependency paths without changing package names or tier edges.
- Dispatch path parity is 52/52; external lockfile packages and all 10 accepted Wave 1 files are unchanged. All four required offline checks passed; nextest ran 22 tests with 22 passed and 0 failed. Revision evidence is recorded under `tmp/impl-03a-p3a-plugins-google-productivity/p3a-02-workspace-plugin-scaffold/`.
- Independent review of this revision remains pending.
