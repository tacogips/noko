# IMPL-03B Wave 3: Workspace Scaffold & Final Offline Lockfile Freeze — Web, Webhooky, S3, Anydoc & Apple (5 Domains, 51 Lib Crates, 6 Binaries)

**Plan ID**: `p3b-02b-scaffold-web-storage-apple`
**Status**: In Progress
**Parent Umbrellas**: `impl-plans/active/p3-plugin-web-webhooky.md`, `impl-plans/active/p3-plugin-s3-anydoc.md`, `impl-plans/active/p3-apple-macos.md`
**Depends On**: `p3b-02a-scaffold-social-messaging`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.1–§1.4, §4.1–§4.2, §5.1–§5.2, §6.1–§6.2); `design-docs/specs/dependencies.md`; `design-docs/specs/architecture.md` (§3.8, §7.1); `packaging/homebrew/units.toml`

---

## 1. Intent, Context, and Non-Goals

Pre-scaffold the remaining 5 Phase 3B domains (4 official plugins: `web`, `webhooky`, `s3`, `anydoc` + D16 standalone `apple`: 51 library subcrates, 6 thin binaries, and 4 `noko-plugin.toml` manifests with ZERO `apple/noko-plugin.toml`), register all 57 new packages in root `Cargo.toml` `workspace.default-members`, and freeze the final `Cargo.lock` offline so ALL 11 Wave 4 implementation plans (`p3b-03` through `p3b-13`) run concurrently under `CARGO_NET_OFFLINE=true --locked` with zero manifest/lockfile contention.

**Non-Goals**:
- Do NOT create `crates/plugins/apple/noko-plugin.toml` (strictly forbidden by D16 and `noko-release-units`).
- Do NOT create any non-Cargo direct subdirectory under `crates/plugins/apple/` (breaks root `Cargo.toml` `"crates/plugins/*/*"` glob).
- Do NOT add any uncached crate (`anydoc`, `tokio-tungstenite`, `quick-xml`, `feed-rs`, `scraper`, `axum`, `secrecy`, `hmac`, `sha2`, `aes-gcm`, `crc32c`, `clap`, `zip`, `flate2`, `hex`, `objc2`) or touch `[profile.dev]`, `[profile.dev.package."*"]`, or Phase 0/1/3A/4A/Wave 2 crates.

### Write Ownership

- **writePaths**: `Cargo.toml`, `Cargo.lock`, `crates/plugins/web`, `crates/plugins/webhooky`, `crates/plugins/s3`, `crates/plugins/anydoc`, `crates/plugins/apple`, `bins/noko-web`, `bins/noko-webhooky`, `bins/noko-s3`, `bins/noko-anydoc`, `bins/noko-apple`, `bins/noko-apple-reader`, `impl-plans/active/p3b-02b-scaffold-web-storage-apple.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/plugins/notion/core/Cargo.toml`, `crates/plugins/gmail/noko-plugin.toml`, and `bins/noko-notion-reader/Cargo.toml`.

### 2.1 Frozen Crate Topology, Tier DAGs & Mandatory Dependencies

Every crate inherits `version/edition/rust-version/license/repository.workspace = true` and `[lints] workspace = true` (`unsafe_code = "forbid"`, `clippy::all = "deny"` — including ALL 21 `crates/plugins/apple/*` subcrates per `IMPL-03B-DR-01` & §1.2(7)). Every library crate pre-declares its needed Layer 0 (`noko-buildinfo`, `noko-cliargs`, `noko-clock`, `noko-flock`, `noko-fsafe`, `noko-httpx`, `noko-kinko`, `noko-procrun`, `noko-redact`, `noko-retry`, `noko-sqlitex`) and Layer 1 (`noko-tool-kit`, plus `noko-acp` for `crates/plugins/web/llm` ONLY — NEVER `noko-ai-agents`) deps plus already-locked workspace deps (`base64`, `bytes`, `chrono`, `chrono-tz`, `fancy-regex`, `form_urlencoded`, `http`, `http-body-util`, `httpdate`, `hyper` with `["client", "server", "http1", "http2"]`, `hyper-util` with `["client", "client-legacy", "server", "server-auto", "http1", "http2", "tokio"]`, `libc`, `rand`, `rand_core`, `regex`, `ring`, `rusqlite`, `rustix` with `["fs", "process", "io"]`, `rustls`, `rustls-pki-types`, `serde` with `["derive"]`, `serde_json` with `["raw_value"]`, `subtle`, `thiserror`, `tokio` with `["io-util", "macros", "net", "process", "rt", "rt-multi-thread", "signal", "sync", "time"]`, `tokio-rustls`, `tokio-util`, `toml`, `tower`, `url`, `uuid` with `["v4"]`, `webpki-roots`, `zeroize`) and dev-deps (`proptest`, `rcgen`, `tempfile`, `wiremock`). Every bin crate pre-declares `[dependencies]` (`anyhow`, `serde_json`, `tokio` with `["macros", "rt-multi-thread"]`, `tokio-util`, L0/L1 deps, and its permitted tier crates ONLY) and `[dev-dependencies]` (`tempfile`, `wiremock`, `tokio` with `["macros", "rt-multi-thread"]`):

1. **Web** (`crates/plugins/web/`):
   - Crates: `noko-plugin-web-core`, `-scrape` (-> `core`), `-strategy` (-> `core`), `-store` (-> `core,strategy`), `-rest` (-> `core`), `-llm` (-> `core` + `noko-acp` + `noko-procrun`; NEVER `noko-ai-agents`), `-learn` (-> `core,scrape,strategy,llm`), `-collect` (-> `core,scrape,strategy`), `-cli` (-> `core,scrape,strategy,store,rest,llm,learn,collect`).
   - Bin: `bins/noko-web` (-> `web-{core,scrape,strategy,store,rest,llm,learn,collect,cli}`).
   - Manifest `crates/plugins/web/noko-plugin.toml`: `id = "web"`, 4 target platforms, actions `collect`/`fetch`/`rest`/`strategy` -> `noko-web` per §1.3.
2. **Webhooky** (`crates/plugins/webhooky/`):
   - Crates: `noko-plugin-webhooky-core`, `-stream` (-> `core` + `tokio-rustls`/`rustls`/`webpki-roots`/`ring`/`base64`), `-verify` (-> `core` + `noko-sqlitex`/`noko-flock`/`ring`/`subtle`), `-cli` (-> `core,stream,verify`).
   - Bin: `bins/noko-webhooky` (-> `webhooky-{core,stream,verify,cli}`).
   - Manifest `crates/plugins/webhooky/noko-plugin.toml`: `id = "webhooky"`, 4 target platforms, actions `stream` (`["noko/webhooky-stream"]`) and `verify` (`["noko/webhooky-verify"]`) -> `noko-webhooky`, `host_scopes = []`.
3. **S3** (`crates/plugins/s3/`):
   - Crates: `noko-plugin-s3-core`, `-config` (-> `core`), `-credfile` (-> `core,config`), `-sigv4` (-> `core`), `-authz` (-> `core`), `-pagetoken` (-> `core`), `-protocol` (-> `core`), `-backend-posix` (-> `core,config` + `rustix`/`noko-fsafe`), `-backend-upstream` (-> `core,config,sigv4,protocol`), `-backend-smb` (-> `core,config`), `-app` (-> `core,config,credfile,sigv4,authz,pagetoken,protocol`), `-server` (-> `core,config,app` + `hyper`/`hyper-util`/`tokio-rustls`/`rustls`), `-cli` (-> `core,config,credfile,backend-posix,backend-upstream,backend-smb,app,server`).
   - Bin: `bins/noko-s3` (-> `s3-{core,config,credfile,sigv4,authz,pagetoken,protocol,backend-posix,backend-upstream,backend-smb,app,server,cli}`).
   - Manifest `crates/plugins/s3/noko-plugin.toml`: `id = "s3"`, 4 target platforms, `[[startup]]` (`name = "serve"`, `executable = "noko-s3"`) and `[[actions]]` (`name = "check"`, `executable = "noko-s3"`, `workflow_ids = ["noko/s3-check"]`, `host_scopes = []`).
4. **Anydoc** (`crates/plugins/anydoc/`):
   - Crates: `noko-plugin-anydoc-core` (+ `rustix`/`noko-fsafe`), `-native` (-> `core`), `-external` (-> `core` + `noko-procrun`/`noko-fsafe`), `-cli` (-> `core,native,external`).
   - Bin: `bins/noko-anydoc` (-> `anydoc-{core,native,external,cli}`).
   - Manifest `crates/plugins/anydoc/noko-plugin.toml`: `id = "anydoc"`, 4 target platforms, action `workflow-convert` -> `noko-anydoc`, `workflow_ids = ["noko/file-markdown-convert", "riela/file-markdown-convert"]`, `host_scopes = []`.
5. **Apple Standalone (`D16`, NO `noko-plugin.toml`)** (`crates/plugins/apple/`):
   - 21 Crates: `noko-plugin-apple-core`, `-config` (-> `core`), `-filestore` (-> `core,config`), `-osa` (-> `core,config`), `-writeretry` (-> `core,config`), `-gql` (-> `core`), `-schema` (-> `core,gql`), `-native` (-> `core,config,osa`), `-notifier-helper` (-> `core`), `-permissions` (-> `core,config,native`), `-calendar` (-> `core,config,native`), `-notes` (-> `core,config,filestore,osa,writeretry`), `-mail` (-> `core,config,filestore,osa,writeretry` + `noko-sqlitex`), `-notifications` (-> `core,config,filestore,osa,native,notifier-helper` + `noko-sqlitex`), `-clock` (-> `core,config,osa,writeretry`), `-phone` (-> `core,config,filestore,native`), `-read` (-> `core,config,filestore,osa,writeretry,gql,schema,native,permissions,calendar,notes,mail,notifications,clock,phone`), `-write` (-> `core,config,filestore,osa,writeretry,gql,schema,native,permissions,calendar,notes,mail,notifications,clock,phone,read`), `-cli` (-> `core,config,filestore,gql,schema`), `-cli-reader` (-> `core,config,filestore,osa,writeretry,gql,schema,native,permissions,calendar,notes,mail,notifications,clock,phone,read,cli`), `-cli-full` (-> `core,config,filestore,osa,writeretry,gql,schema,native,permissions,calendar,notes,mail,notifications,clock,phone,read,write,cli,notifier-helper`).
   - Bins: `bins/noko-apple-reader` (-> `apple-{core,config,filestore,osa,writeretry,gql,schema,native,notifier-helper,permissions,calendar,notes,mail,notifications,clock,phone,read,cli,cli-reader}`; **FORBIDS `noko-plugin-apple-write` and `noko-plugin-apple-cli-full`!**), `bins/noko-apple` (-> `apple-{...,read,write,cli,cli-full}`).
   - **NO `crates/plugins/apple/noko-plugin.toml`!**

---

## 3. Key Invariants & Pitfalls

- Double-check `bins/noko-apple-reader/Cargo.toml` NEVER depends transitively on `noko-plugin-apple-write` or `noko-plugin-apple-cli-full`.
- Double-check `crates/plugins/web/llm/Cargo.toml` depends on `noko-acp` and `noko-procrun` ONLY, never `noko-ai-agents`.
- Double-check `Cargo.toml` `default-members` includes all 57 newly added packages and preserves `[profile.dev]` / `[profile.dev.package."*"]` verbatim.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check --workspace --all-targets --locked` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -- --check` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets --locked -- -D warnings` -> exit 0.
4. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest -p noko-release-units --locked` -> exit 0 (confirms all 20 Phase 3B binaries + 10 manifests + D16 standalone Apple pass every graph, lint, D12, and catalog check).

- [x] All 51 library subcrates, 6 binaries, and 4 `noko-plugin.toml` manifests (zero Apple manifest) scaffolded and frozen in `Cargo.toml` + `Cargo.lock`.
- [x] All 4 verification commands exit 0 offline under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 3.

### Implementation session: 2026-11-29
- **Status**: Implementation complete; formal review and integration remain downstream.
- Scaffolded 51 libraries, six binaries, and four official manifests; Apple has no manifest. Registered all 57 packages and generated the lockfile offline.
- All four required offline gates passed with compiler wrappers cleared. Logs: `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-02b-scaffold-web-storage-apple/{check-agent,fmt-agent,clippy-agent,nextest-agent}.log`; nextest ran 23 tests, all passed.
- Used rustix features `fs` and `process`; the locked version has no `io` feature.

### Retry session: 2026-11-29
- Preserved Wave 3 scaffold SHA-256 `00c39aef2bd3a5eb184ecf4aa23df4ab88e9dbb6c321a4f1999590f4e1e01f20` (sorted paths and file-content digests); 51 library manifests, six binaries, four plugin manifests, no Apple manifest.
- Offline check, fmt, clippy and nextest passed; nextest ran 23 tests, all passed. Fresh logs: `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-02b-scaffold-web-storage-apple/retry-{check,fmt,clippy,nextest}.log`. Formal reviews and integration remain downstream.
