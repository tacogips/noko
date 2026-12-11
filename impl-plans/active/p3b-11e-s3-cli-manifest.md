# IMPL-03B-CONT Wave 3: S3 CLI, D20 Manifest Fixed Args & Thin Binary (`bins/noko-s3`)

**Plan ID**: `p3b-11e-s3-cli-manifest`
**Status**: Ready
**Parent Plan**: `impl-plans/active/p3b-11-plugin-s3.md`
**Depends On**: `["p3b-11a-s3-domain-security", "p3b-11b-s3-backend-posix", "p3b-11c-s3-backends-remote", "p3b-11d-s3-app-server"]`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.2–§1.4, §5.1, §9.2); `design-docs/specs/design-server-cli-bots-ask.md` (§4.1)

---

## 1. Intent, Context, and Non-Goals

Implement `crates/plugins/s3/cli`, `bins/noko-s3`, and update `crates/plugins/s3/noko-plugin.toml` with distinct fixed manifest argv prefixes (`args = ["serve"]` for `[[startup]]` `serve`; `args = ["check"]` for `[[actions]]` `check`), host-mode owner config resolution (`<NOKO_PLUGIN_CONFIG_DIR>/config.json`), check anti-escalation guards, standalone CLI support, and complete S3 entry-point + `noko-release-units` verification (`IMPL-03B-CONT-DREV-01`).

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, `packaging/homebrew/units.toml`, or `crates/tooling/*`.
- Do NOT print `"gateway"` in `--help`, `--version`, error output, or `noko-plugin.toml` description (D12).
- Do NOT call `std::env::var*` in `crates/plugins/s3/cli` (snapshot `EnvMap` strictly in `bins/noko-s3/src/main.rs`).
- Keep every Rust source file strictly under 1,000 lines and inherit workspace `unsafe_code = "forbid"`.

### Write Ownership

- **writePaths**: `crates/plugins/s3/noko-plugin.toml`, `crates/plugins/s3/cli/src`, `crates/plugins/s3/cli/tests`, `bins/noko-s3/src`, `bins/noko-s3/tests`, `impl-plans/active/p3b-11e-s3-cli-manifest.md`, `impl-plans/active/p3b-11-plugin-s3.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `bins/noko-webhooky/src/main.rs` (thin `EnvMap` snapshot entrypoint) and `crates/plugins/webhooky/cli/src/lib.rs` (CLI command dispatch with injected deps).

1. **`crates/plugins/s3/noko-plugin.toml`**:
   - Preserve `id = "s3"`, `name = "s3"`, `version = "0.1.0"`, `min_noko_version = "0.1.0"`, D12-clean `description` (zero `"gateway"`), `platforms = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]`.
   - `[[startup]]`: `name = "serve"`, `executable = "noko-s3"`, `args = ["serve"]`, `host_scopes = []`.
   - `[[actions]]`: `name = "check"`, `executable = "noko-s3"`, `args = ["check"]`, `workflow_ids = ["noko/s3-check"]`, `host_scopes = []`.
2. **`crates/plugins/s3/cli/src/` (`noko-plugin-s3-cli`)**:
   - Subcommands: `--help` / `-h` (exit 0), `--version` (exit 0, `noko-buildinfo` version without `"gateway"`), `serve`, `check`.
   - **Standalone CLI mode (`NOKO_PLUGIN_ID` absent in `EnvMap`)**: requires explicit `--config <path>` for `serve` and `check`; missing `--config` returns a typed CLI/config error (non-zero exit).
   - **Plugin host mode (`NOKO_PLUGIN_ID` present in `EnvMap`)**:
     - Resolves owner config strictly as `<NOKO_PLUGIN_CONFIG_DIR>/config.json` (validated via `noko-fsafe` owner/no-symlink checks; zero fallback to CWD or ambient paths).
     - Missing/empty `NOKO_PLUGIN_CONFIG_DIR` or missing/unreadable/invalid `<NOKO_PLUGIN_CONFIG_DIR>/config.json` returns a typed `CliError::MissingConfig` / `InvalidConfig` (non-zero exit).
     - Anti-escalation: under `check` (and `serve`) in plugin mode, any trailing positional subcommand token (e.g., `["check", "serve"]`) or `--config` / `-c` override flag (e.g., `["check", "--config", "/tmp/other.json"]`) is rejected fail-closed with a typed policy/usage error before loading config or launching a server.
   - Injectable `CliDeps` trait (with fail-closed test default and production builder called ONLY from `bins/noko-s3/src/main.rs`) selecting `PosixBackend`, `UpstreamBackend`, or `SmbBackend` from `S3Config` and constructing `Application` via `noko_plugin_s3_app::Application::from_config(...)` (zero direct `authz`/`pagetoken` imports in `cli`, per `PREV-04`).
3. **`bins/noko-s3/src/main.rs`**:
   - Thin composition root snapshotting `std::env::args().skip(1)` and `EnvMap` (`std::env::vars().collect()`), wiring production `CliDeps`, handling Ctrl-C / SIGTERM via `CancellationToken`, and exiting with the returned status code.
4. **`impl-plans/active/p3b-11-plugin-s3.md`**:
   - Update completion checkboxes and Progress Log once all 14 S3 packages (`13 libs + bins/noko-s3`) and `noko-release-units` pass.

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Never fall back to `./config.json` or ambient env in plugin mode. Never accept `--config` in plugin mode to override `<NOKO_PLUGIN_CONFIG_DIR>/config.json`. Ensure `crates/plugins/s3/noko-plugin.toml` parses cleanly through `noko-release-units`.
- **Required Tests (`IMPL-03B-CONT-DREV-01` entry-point assertions)**:
  - Host startup (`args = ["serve"]`, `NOKO_PLUGIN_ID = "s3"`, `NOKO_PLUGIN_CONFIG_DIR = <tmp>`) with valid `<tmp>/config.json` and fake deps -> selects `serve` with owner config.
  - Workflow action (`args = ["check"]`, `NOKO_PLUGIN_ID = "s3"`, `NOKO_PLUGIN_CONFIG_DIR = <tmp>`) with valid `<tmp>/config.json` and fake deps -> runs `check` to completion and exits `0`.
  - Missing `NOKO_PLUGIN_CONFIG_DIR` or absent `<tmp>/config.json` in plugin mode -> fails closed with typed config error (non-zero exit).
  - Trailing workflow args on `check`: `["check", "serve"]` and `["check", "--config", "/tmp/evil.json"]` in plugin mode -> fail closed without switching to `serve` or replacing owner config.
  - Standalone `["serve", "--config", "<tmp>/config.json"]` and `["check", "--config", "<tmp>/config.json"]` without `NOKO_PLUGIN_ID` -> succeed with fake deps; `--help` and `--version` exit `0` with zero `"gateway"` wording.
  - Manifest test parses `crates/plugins/s3/noko-plugin.toml` and asserts `startup[0].args == ["serve"]`, `actions[0].args == ["check"]`, `executable == "noko-s3"`, and `host_scopes == []`.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-s3-cli -p noko-s3 -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-s3-cli -p noko-s3 --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-s3-cli -p noko-s3 -p noko-release-units -p noko-archtest --locked` -> exit 0.
4. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-s3-core -p noko-plugin-s3-config -p noko-plugin-s3-credfile -p noko-plugin-s3-sigv4 -p noko-plugin-s3-authz -p noko-plugin-s3-pagetoken -p noko-plugin-s3-protocol -p noko-plugin-s3-backend-posix -p noko-plugin-s3-backend-upstream -p noko-plugin-s3-backend-smb -p noko-plugin-s3-app -p noko-plugin-s3-server -p noko-plugin-s3-cli -p noko-s3 --locked` -> exit 0.

- [ ] `crates/plugins/s3/noko-plugin.toml` declares `args = ["serve"]` and `args = ["check"]` with `noko-s3` and `host_scopes = []`.
- [ ] `crates/plugins/s3/cli` and `bins/noko-s3` pass all plugin-mode, anti-escalation, standalone, `noko-release-units`, and `noko-archtest` checks under `--locked`; Progress Logs updated in both this plan and `impl-plans/active/p3b-11-plugin-s3.md`.

---

## Progress Log

### Session: 2026-12-03 — P11-FIX-BIN-S3
- Wired the standalone binary and CLI for POSIX and upstream S3, including owner-config policy, credential loading, shutdown handling, and binary integration tests.
- Added fixed startup and action arguments to the plugin manifest.
- Samba remains incomplete: the existing backend provides a `Share` interface and fake implementation but no production transport. Samba configuration fails closed.
- Locked offline binary/CLI nextest (5 tests), architecture nextest (28 tests), strict Clippy, package formatting, Hakari verification, release build, and help/POSIX check smokes passed. Logs are under `target/IMPL-07/evidence/P11-FIX-BIN-S3/`.
- Completion remains open pending the Samba transport.

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B-CONT` Wave 3.

### Session: 2026-12-03 — review repairs
- Added binary coverage for version output, standalone missing config, and plugin mode with missing, empty, or absent owner configuration.
- Refreshed binary/CLI and architecture nextest, strict Clippy, and package format evidence; release-units nextest also passed. Logs are in `target/IMPL-07/evidence/P11-FIX-BIN-S3/`.
- Replaced a terminated release-build log with a foreground locked offline build (exit 0), then reran the help and POSIX check smokes (both exit 0); see `release.log`, `smoke-help.log`, and `smoke-check.log` in that evidence directory.
- Remaining follow-ups: production Samba transport, deeper shutdown and upstream-backend coverage, and a structured TOML manifest assertion. Completion remains open.
