# IMPL-03B Wave 4 / IMPL-03B-CONT: S3 Official Plugin (`crates/plugins/s3`, `bins/noko-s3`)

**Plan ID**: `p3b-11-plugin-s3`
**Status**: Ready (Decomposed for `IMPL-03B-CONT` into 5 Disjoint Executable Plans `p3b-11a`..`p3b-11e`)
**Parent Umbrella**: `impl-plans/active/p3-plugin-s3-anydoc.md`
**Depends On**: `p3b-02b-scaffold-web-storage-apple` (committed at HEAD `d0ae18503f07c5cd5e2c5ea47e1c149cff8ac89d`)
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.1–§1.4 `IMPL-03B-DR-01`/`DR-04`, §5.1, §7.2(4), §8 `W4-D21-10`, §9.2); `formal/NokoSpec/Plugins/SocialWebApple/S3AnydocPolicy.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the S3 official plugin (`noko-plugin-s3-{core,config,credfile,sigv4,authz,pagetoken,protocol,backend-posix,backend-upstream,backend-smb,app,server,cli}`), D20 manifest (`crates/plugins/s3/noko-plugin.toml` with distinct fixed argv prefixes `args = ["serve"]` for `[[startup]]` and `args = ["check"]` for `[[actions]]` `noko/s3-check`, resolving host-mode owner config from `<NOKO_PLUGIN_CONFIG_DIR>/config.json` per `IMPL-03B-CONT-DREV-01`), and standalone/plugin binary (`bins/noko-s3`), including SigV4 raw-path verification/signing, default-deny authorization, `ring` AES-256-GCM pagination tokens, pure-Rust S3 XML & Castagnoli CRC32C (`IMPL-03B-DR-01`), S3's own safe `rustix::fs` fd-relative `PosixCommitOps` + `SyncTraceHook` durability seam for `relaxed`/`data`/`strict` (`IMPL-03B-DR-04`, `W4-D21-10`), upstream/SMB backends, and bounded HTTP/1.1 `hyper`/`hyper-util` server with `CancellationToken` + `JoinSet` drain before backend close.

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or `crates/foundation/noko-fsafe/`.
- Do NOT pull `quick-xml`, `axum`, `aes-gcm`, `crc32c`, or `secrecy` (`IMPL-03B-DR-01`).
- Do NOT print `"gateway"` in user-facing CLI help, errors, or manifest descriptions (internal `.s3-gateway-*` disk compatibility constants and `/.well-known/s3-gateway/` routes remain strictly internal).

### Executable Sub-Plan Decomposition (`IMPL-03B-CONT`)

To keep every GPT-6.1 Terra worker focused, independently verifiable, and 100% write-disjoint, execution is partitioned into 3 shallow waves (5 child plans):

| Wave | Plan ID | Plan Path | Depends On | Owned Crates / Paths |
|---|---|---|---|---|
| Wave 1 | `p3b-11a-s3-domain-security` | `impl-plans/active/p3b-11a-s3-domain-security.md` | `[]` | `crates/plugins/s3/{core,config,credfile,sigv4,authz,pagetoken,protocol}` |
| Wave 2 | `p3b-11b-s3-backend-posix` | `impl-plans/active/p3b-11b-s3-backend-posix.md` | `p3b-11a-s3-domain-security` | `crates/plugins/s3/backend-posix` |
| Wave 2 | `p3b-11c-s3-backends-remote` | `impl-plans/active/p3b-11c-s3-backends-remote.md` | `p3b-11a-s3-domain-security` | `crates/plugins/s3/{backend-upstream,backend-smb}` |
| Wave 2 | `p3b-11d-s3-app-server` | `impl-plans/active/p3b-11d-s3-app-server.md` | `p3b-11a-s3-domain-security` | `crates/plugins/s3/{app,server}` |
| Wave 3 | `p3b-11e-s3-cli-manifest` | `impl-plans/active/p3b-11e-s3-cli-manifest.md` | `p3b-11a`, `p3b-11b`, `p3b-11c`, `p3b-11d` | `crates/plugins/s3/noko-plugin.toml`, `crates/plugins/s3/cli`, `bins/noko-s3`, `impl-plans/active/p3b-11-plugin-s3.md` |

---

## 2. Key Contracts & DREV-01 Reconciliation

- **Manifest & Dual-Mode CLI (`IMPL-03B-CONT-DREV-01`, `p3b-11e-s3-cli-manifest`)**:
  - `crates/plugins/s3/noko-plugin.toml`: `[[startup]]` `serve` declares `executable = "noko-s3"`, `args = ["serve"]`, `host_scopes = []`; `[[actions]]` `check` declares `executable = "noko-s3"`, `args = ["check"]`, `workflow_ids = ["noko/s3-check"]`, `host_scopes = []`.
  - Plugin host mode (`NOKO_PLUGIN_ID` present in `EnvMap`): resolves owner config strictly from `<NOKO_PLUGIN_CONFIG_DIR>/config.json` via `noko-fsafe`; missing `NOKO_PLUGIN_CONFIG_DIR` or missing/invalid `config.json` fails closed with a typed config error; trailing workflow inputs on `check` cannot switch to `serve` or override `--config`.
  - Standalone CLI mode (`NOKO_PLUGIN_ID` absent): `noko-s3 --help | --version | serve --config <path> | check --config <path>` remains intact.
- **POSIX Durability Seam (`IMPL-03B-DR-04`, `p3b-11b-s3-backend-posix`)**:
  - Execute real `rustix::fs` `openat`/`fsync`/`renameat`/`unlinkat` per `DurabilityMode` (`Relaxed` -> `[PublishRename]`, `Data` -> `[FileSync, PublishRename]`, `Strict` -> `[FileSync, PublishRename, DirSync]`) with `SyncTraceHook` at the real syscall boundary and 3-point `FaultInjector` + `RecoverPendingCommits`.

---

## 3. Aggregate S3 Verification & Completion Criteria

Run in foreground after `p3b-11e-s3-cli-manifest`:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-s3-core -p noko-plugin-s3-config -p noko-plugin-s3-credfile -p noko-plugin-s3-sigv4 -p noko-plugin-s3-authz -p noko-plugin-s3-pagetoken -p noko-plugin-s3-protocol -p noko-plugin-s3-backend-posix -p noko-plugin-s3-backend-upstream -p noko-plugin-s3-backend-smb -p noko-plugin-s3-app -p noko-plugin-s3-server -p noko-plugin-s3-cli -p noko-s3 -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-s3-core -p noko-plugin-s3-config -p noko-plugin-s3-credfile -p noko-plugin-s3-sigv4 -p noko-plugin-s3-authz -p noko-plugin-s3-pagetoken -p noko-plugin-s3-protocol -p noko-plugin-s3-backend-posix -p noko-plugin-s3-backend-upstream -p noko-plugin-s3-backend-smb -p noko-plugin-s3-app -p noko-plugin-s3-server -p noko-plugin-s3-cli -p noko-s3 --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-s3-core -p noko-plugin-s3-config -p noko-plugin-s3-credfile -p noko-plugin-s3-sigv4 -p noko-plugin-s3-authz -p noko-plugin-s3-pagetoken -p noko-plugin-s3-protocol -p noko-plugin-s3-backend-posix -p noko-plugin-s3-backend-upstream -p noko-plugin-s3-backend-smb -p noko-plugin-s3-app -p noko-plugin-s3-server -p noko-plugin-s3-cli -p noko-s3 -p noko-release-units -p noko-archtest --locked` -> exit 0.

- [ ] All 13 S3 library crates, `crates/plugins/s3/noko-plugin.toml` (`args = ["serve"]` / `args = ["check"]`), and `bins/noko-s3` implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [ ] All durability-mode syscall trace tests, crash recovery tests, shutdown ordering tests, DREV-01 manifest/entry-point tests, and Lean-invariant tests pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 4.

### Session: 2026-11-29 — `IMPL-03B-CONT` reconciliation & decomposition
- **Status**: Reconciled with `IMPL-03B-CONT-DREV-01` (manifest fixed `args`, `<NOKO_PLUGIN_CONFIG_DIR>/config.json` resolution, `check` anti-escalation) and partitioned into 5 write-disjoint executable plans (`p3b-11a`..`p3b-11e`).

### Session: 2026-12-03 — P11-FIX-S3-SMB
- Samba configuration now reaches the SMB backend constructor and reports the missing approved SMB2/3 transport explicitly. The existing transport seam is covered by offline fake-share tests.
- Production SMB support remains blocked on the client-intake owner decision recorded in `target/IMPL-07/evidence/P11-FIX-S3-SMB/findings.md`; it is not a completed production backend.
- Scoped locked offline nextest, architecture nextest, strict clippy, package formatting, and hakari verify passed; complete logs are in `target/IMPL-07/evidence/P11-FIX-S3-SMB/`.

### Session: 2026-12-03 — SMB review repair
- Passed Samba configuration to the fail-closed production constructor and added a binary `check --config` regression test for its specific diagnostic.
- Scoped offline nextest passed 16 tests and architecture nextest passed 28; strict clippy, package formatting, and hakari verify passed. Logs with exit statuses are under `target/IMPL-07/evidence/P11-FIX-S3-SMB/`.
- Production transport and root-prefix confinement testing remain pending approved SMB client intake.
