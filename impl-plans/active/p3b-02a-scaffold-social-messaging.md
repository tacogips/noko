# IMPL-03B Wave 2: Workspace Scaffold & Offline Lockfile Freeze — Social & Messaging Plugins (6 Plugins, 40 Lib Crates, 14 Binaries)

**Plan ID**: `p3b-02a-scaffold-social-messaging`
**Status**: In Progress
**Parent Umbrellas**: `impl-plans/active/p3-plugin-x-instagram.md`, `impl-plans/active/p3-plugin-meta-tiktok.md`, `impl-plans/active/p3-plugin-resend-thread.md`
**Depends On**: `p3b-01-release-units-validation`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.1–§1.4, §2.1–§2.4, §3.1–§3.2); `design-docs/specs/dependencies.md`; `design-docs/specs/architecture.md` (§3.8, §7.1); `packaging/homebrew/units.toml`

---

## 1. Intent, Context, and Non-Goals

Pre-scaffold the 6 Social & Messaging official plugins (40 library subcrates + 14 thin tier-isolated binaries + 6 declarative `noko-plugin.toml` manifests), promote already-locked crates (`subtle`, `form_urlencoded`, `httpdate`) into root `[workspace.dependencies]`, register all 54 new packages in root `Cargo.toml` `workspace.default-members`, and update `Cargo.lock` offline so Wave 4 workers (`p3b-03`..`p3b-08`) run in parallel strictly under `CARGO_NET_OFFLINE=true --locked` with zero `Cargo.toml`/`Cargo.lock` edits.

**Non-Goals**:
- Do NOT scaffold Web, Webhooky, S3, Anydoc, or Apple (owned by Wave 3 `p3b-02b-scaffold-web-storage-apple`).
- Do NOT write full plugin business logic here — only compiling minimal stubs (`src/lib.rs`, `src/main.rs`) and complete frozen `Cargo.toml` + `noko-plugin.toml` manifests.
- Do NOT add any crate not already present in `Cargo.lock` / `/Users/taco/gits/tacogips/noko/.mise/cache/cargo`.
- Do NOT modify `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, `[workspace.lints]`, or any Phase 0/1/3A/4A crate.

### Write Ownership

- **writePaths**: `Cargo.toml`, `Cargo.lock`, `crates/plugins/x`, `crates/plugins/instagram`, `crates/plugins/meta-marketing`, `crates/plugins/tiktok-business`, `crates/plugins/resend`, `crates/plugins/thread`, `bins/noko-x-reader`, `bins/noko-x-writer`, `bins/noko-instagram-reader`, `bins/noko-instagram-writer`, `bins/noko-meta-marketing-reader`, `bins/noko-meta-marketing-writer`, `bins/noko-meta-marketing-deleter`, `bins/noko-meta-marketing-trusted-head-broker`, `bins/noko-tiktok-business-reader`, `bins/noko-tiktok-business-writer`, `bins/noko-resend-reader`, `bins/noko-resend-writer`, `bins/noko-thread-reader`, `bins/noko-thread-writer`, `impl-plans/active/p3b-02a-scaffold-social-messaging.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/plugins/notion/core/Cargo.toml`, `crates/plugins/notion/noko-plugin.toml`, `crates/plugins/gmail/noko-plugin.toml`, and `bins/noko-notion-reader/Cargo.toml` + `src/main.rs`.

### 2.1 Root `Cargo.toml` & `Cargo.lock`

1. Keep `workspace.members` unchanged (`"crates/plugins/*/*"` and `"bins/*"` already match all 54 new packages).
2. Add all 40 library crates and 14 binary crates below to `workspace.default-members`.
3. Promote ONLY these already-locked crates into `[workspace.dependencies]` (verified in `Cargo.lock`):
   - `subtle = { version = "=2.6.1" }`
   - `form_urlencoded = { version = "=1.2.3" }`
   - `httpdate = { version = "=1.0.3" }`
4. Regenerate `Cargo.lock` offline (`CARGO_NET_OFFLINE=true cargo check --workspace --all-targets`) — verify zero network access and zero new external crate versions.

### 2.2 Frozen Crate Topology, Tier DAGs & Mandatory Dependencies

Every crate manifest uses `version/edition/rust-version/license/repository.workspace = true` and `[lints] workspace = true` (`unsafe_code = "forbid"`, `clippy::all = "deny"`). Every library crate pre-declares its needed Layer 0 (`noko-buildinfo`, `noko-cliargs`, `noko-clock`, `noko-flock`, `noko-fsafe`, `noko-httpx`, `noko-kinko`, `noko-procrun`, `noko-redact`, `noko-retry`, `noko-sqlitex`) and Layer 1 (`noko-tool-kit`, `noko-oauth`) deps plus workspace deps (`base64`, `bytes`, `chrono`, `form_urlencoded`, `http`, `http-body-util`, `httpdate`, `hyper` with `["client", "server", "http1", "http2"]`, `hyper-util` with `["client", "client-legacy", "server", "server-auto", "http1", "http2", "tokio"]`, `rand_core`, `regex`, `ring`, `rustix` with `["fs", "process", "io"]`, `rustls`, `rustls-pki-types`, `serde` with `["derive"]`, `serde_json` with `["raw_value"]`, `subtle`, `thiserror`, `tokio` with `["io-util", "macros", "net", "rt", "rt-multi-thread", "sync", "time"]`, `tokio-rustls`, `tokio-util`, `toml`, `url`, `uuid` with `["v4"]`, `webpki-roots`, `zeroize`) and dev-deps (`proptest`, `tempfile`, `wiremock`, `rcgen`). Every bin crate pre-declares `[dependencies]` (`anyhow`, `serde_json`, `tokio` with `["macros", "rt-multi-thread"]`, `tokio-util`, L0/L1 deps, and its permitted tier crates ONLY) and `[dev-dependencies]` (`tempfile`, `wiremock`, `tokio` with `["macros", "rt-multi-thread"]`):

1. **X** (`crates/plugins/x/`):
   - Crates: `noko-plugin-x-core` (`core`), `noko-plugin-x-read` (`read` -> `core`), `noko-plugin-x-write` (`write` -> `core`), `noko-plugin-x-cli` (`cli` -> `core`).
   - Bins: `bins/noko-x-reader` (-> `x-{core,read,cli}`; forbids `x-write`), `bins/noko-x-writer` (-> `x-{core,write,cli}`; forbids `x-read`).
   - Manifest `crates/plugins/x/noko-plugin.toml`: `id = "x"`, `platforms = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]`, D12-clean description, actions `read`/`collect`/`digest` -> `noko-x-reader` and `write` -> `noko-x-writer` matching §1.3 `workflow_ids` and `host_scopes = []`.
2. **Instagram** (`crates/plugins/instagram/`):
   - Crates: `noko-plugin-instagram-core`, `-webhook` (-> `core`), `-read` (-> `core,webhook`), `-write` (-> `core,webhook`), `-cli` (-> `core`), `-cli-reader` (-> `core,webhook,read,cli`), `-cli-writer` (-> `core,webhook,write,cli`).
   - Bins: `bins/noko-instagram-reader` (-> `core,webhook,read,cli,cli-reader`; forbids `write,cli-writer`), `bins/noko-instagram-writer` (-> `core,webhook,write,cli,cli-writer`; forbids `read,cli-reader`).
   - Manifest `crates/plugins/instagram/noko-plugin.toml`: `id = "instagram"`, 4 target platforms, actions `read` -> `noko-instagram-reader`, `write` -> `noko-instagram-writer` per §1.3.
3. **Meta Marketing** (`crates/plugins/meta-marketing/`):
   - Crates: `noko-plugin-meta-core`, `-catalog` (no core dep needed or depends on `meta-core`), `-read` (-> `core,catalog`), `-cli-reader` (-> `core,catalog,read`), `-deleter` (-> `core,catalog`), `-cli-deleter` (-> `core,catalog,deleter`), `-trustedhead` (retains the full L0/L1 + workspace baseline dependencies including `noko-fsafe`, `noko-flock`, `noko-cliargs`, `noko-buildinfo`, `noko-tool-kit`, `serde` with `["derive"]`, `serde_json`, `thiserror`, `tokio`, `tokio-util`, `rustix` with `["fs", "process", "io"]`, `proptest`, `tempfile`, while having **ZERO intra-plugin dependency on `noko-plugin-meta-core` or any Meta `read`/`write`/`deleter`/`journal` crate**), `-cli-broker` (retains the same full L0/L1 + workspace baseline dependencies and depends intra-plugin **ONLY on `noko-plugin-meta-trustedhead`** — ZERO dependency on `noko-plugin-meta-core` or any Meta `read`/`write`/`deleter`/`journal` crate), `-journal` (-> `core,trustedhead`), `-write` (-> `core,catalog,trustedhead,journal`), `-cli-writer` (-> `core,catalog,trustedhead,journal,write`).
   - Bins: `bins/noko-meta-marketing-reader` (-> `core,catalog,read,cli-reader`), `bins/noko-meta-marketing-deleter` (-> `core,catalog,deleter,cli-deleter`), `bins/noko-meta-marketing-trusted-head-broker` (-> `trustedhead,cli-broker`; forbids `core,read,write,deleter,journal`), `bins/noko-meta-marketing-writer` (-> `core,catalog,trustedhead,journal,write,cli-writer`; forbids `read,deleter`).
   - Manifest `crates/plugins/meta-marketing/noko-plugin.toml`: `id = "meta-marketing"`, 4 target platforms, actions `read`/`write`/`delete` ONLY (NEVER bind `noko-meta-marketing-trusted-head-broker`).
4. **TikTok Business** (`crates/plugins/tiktok-business/`):
   - Crates: `noko-plugin-tiktok-core`, `-read` (-> `core`), `-cli-reader` (-> `core,read`), `-write` (-> `core`), `-cli-writer` (-> `core,write`).
   - Bins: `bins/noko-tiktok-business-reader` (-> `core,read,cli-reader`), `bins/noko-tiktok-business-writer` (-> `core,write,cli-writer`).
   - Manifest `crates/plugins/tiktok-business/noko-plugin.toml`: `id = "tiktok-business"`, 4 target platforms, actions `read`/`write` per §1.3.
5. **Resend** (`crates/plugins/resend/`):
   - Crates: `noko-plugin-resend-core`, `-model` (-> `core`), `-cli` (-> `core,model`), `-read` (-> `core,model`), `-cli-reader` (-> `core,model,read,cli`), `-write` (-> `core,model,read`), `-cli-writer` (-> `core,model,read,write,cli`).
   - Bins: `bins/noko-resend-reader` (-> `core,model,read,cli,cli-reader`; forbids `write,cli-writer`), `bins/noko-resend-writer` (-> `core,model,read,write,cli,cli-writer`; forbids `cli-reader`).
   - Manifest `crates/plugins/resend/noko-plugin.toml`: `id = "resend"`, 4 target platforms, actions `read`/`write` per §1.3.
6. **Thread** (`crates/plugins/thread/`):
   - Crates: `noko-plugin-thread-core`, `-cli` (-> `core`), `-read` (-> `core`), `-cli-reader` (-> `core,read,cli`), `-write` (-> `core`), `-cli-writer` (-> `core,write,cli`).
   - Bins: `bins/noko-thread-reader` (-> `core,read,cli,cli-reader`), `bins/noko-thread-writer` (-> `core,write,cli,cli-writer`).
   - Manifest `crates/plugins/thread/noko-plugin.toml`: `id = "thread"`, 4 target platforms, actions `read`/`write` per §1.3.

---

## 3. Key Invariants & Pitfalls

- `serde_json` MUST enable `features = ["raw_value"]` where verbatim JSON passthrough is needed (`resend`, `x`).
- Verify `noko-plugin-meta-trustedhead` and `noko-plugin-meta-cli-broker` have ZERO dependency on `noko-plugin-meta-core` (`units.toml` forbids `noko-plugin-meta-core` for `noko-meta-marketing-trusted-head-broker`).
- Stub `main.rs` files MUST NOT include `"gateway"` in help/version strings and MUST NOT import ambient `std::env` into any library crate.
- Every `noko-plugin.toml` description MUST obey D12 (zero `"gateway"`).

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check --workspace --all-targets --locked` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -- --check` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets --locked -- -D warnings` -> exit 0.
4. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest -p noko-release-units --locked` -> exit 0 (proves all 14 new binary tier graphs, zero cross-plugin coupling, `unsafe_code = "forbid"`, D12 descriptions, and 6 manifests pass live validation).

- [x] All 40 library subcrates, 14 binaries, and 6 `noko-plugin.toml` manifests scaffolded and registered in `Cargo.toml` + `Cargo.lock`.
- [x] All 4 verification commands exit 0 offline under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 2.

### Session: 2026-11-29 — Implementation
- Scaffolded 40 libraries, 14 binaries, and six manifests, registered default members, and generated the lockfile offline without changing external package versions.
- All four plan verification gates passed: workspace check, formatting, clippy, and nextest (23 passed). Complete logs are in `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-02a-scaffold-social-messaging/`. Verification used the installed Rust toolchain directly with the compiler wrapper disabled because the configured sccache was denied by the environment.
- The locked rustix version has no `io` feature; its `fs` and `process` features are enabled. Formal review and integration remain downstream.
