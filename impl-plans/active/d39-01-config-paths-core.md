# Implementation Plan: D39-01 Foundation Config Path Resolution Core

- **Plan ID**: `d39-01-config-paths-core`
- **Status**: `In Progress`
- **Wave**: `1`
- **Depends On**: `[]`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§2.1, §2.2, §2.3, §7.1)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `crates/foundation/noko-cliargs/src/lib.rs`
  - `crates/foundation/noko-cliargs/src/config_paths.rs`
  - `target/d39-build/d39-01-config-paths-core`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-01-config-paths-core`

## 1. Intent & Repository Context

Implement the pure, zero-I/O, zero-env-read Layer-0 configuration path resolver in `noko-cliargs` that serves as the shared Rust oracle/implementation core for both `src/composition/config.rs` (Wave 2) and `noko-formal-harness` (`Foundation.ConfigPaths`, Wave 2). Because `noko-cliargs` already depends on `serde` and `thiserror`, enforces `#![forbid(unsafe_code)]`, and is a direct dependency of both `noko` and `noko-formal-harness`, placing the pure path-resolution model here avoids adding any new workspace crate or touching `Cargo.toml`/`Cargo.lock`.

## 2. Non-Goals & Forbidden Changes

- Do NOT read `std::env::var`, `std::env::vars`, or perform any filesystem I/O inside `noko-cliargs` (enforced by `noko-archtest` `EnvIsolation`).
- Do NOT parse TOML files or enforce `0600` file permissions here (that belongs to `src/composition/config.rs` in `d39-07`).
- Do NOT modify `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, or `testdata/audit/signoff.toml`.
- Keep every touched `.rs` file strictly under `1000` lines with `#![forbid(unsafe_code)]`.

## 3. Target Files, Exact Symbols & Signatures

Pattern to imitate: `crates/foundation/noko-cliargs/src/lib.rs` (pure `serde` + `thiserror` domain model with unit tests).

1. `crates/foundation/noko-cliargs/src/lib.rs`:
   - Export `pub mod config_paths;`.
2. `crates/foundation/noko-cliargs/src/config_paths.rs` (new file):
   - `#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)] pub enum ConfigPathError`:
     - `InvalidXdgConfigHome(String)`
     - `MissingOrInvalidHome`
     - `InvalidAbsolutePath { field: &'static str, value: String }`
     - `InvalidUrl { field: &'static str, value: String }`
     - `InvalidDefaultContainer(String)`
   - `#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)] #[serde(rename_all = "lowercase")] pub enum ConfigPathSource { Xdg, Home }`
   - `#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)] pub struct ConfigLocation { pub path: PathBuf, pub source: ConfigPathSource }`
   - `#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)] #[serde(deny_unknown_fields)] pub struct DefaultContainerConfig { pub profile: Option<String>, pub runtime: Option<String>, pub image: Option<String> }`
   - `#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)] pub struct ConfigFile`:
     - Optional override fields corresponding to `[paths]` (`database`, `artifact_root`, `event_root`, `web_auth_root`), `[plugin.catalog]` (`url`), `[tools]` (`git_executable`, `voice_helper_path`), and `[sandbox.default_container]` (`DefaultContainerConfig`).
   - `#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)] pub struct ResolvedRuntimePaths`:
     - `database: PathBuf`, `artifact_root: PathBuf`, `event_root: PathBuf`, `web_auth_root: PathBuf`, `plugin_catalog_url: Option<String>`, `git_executable: Option<PathBuf>`, `voice_helper_path: Option<PathBuf>`, `default_container: DefaultContainerConfig`.
   - Pure functions (1-to-1 with `formal/NokoSpec/Foundation/ConfigPaths.lean`):
     - `pub fn is_valid_abs_path(p: &str) -> bool`: returns `true` iff `!p.is_empty()`, starts with `'/'`, contains no NUL byte (`'\0'`), contains no `'..'` path segment (split on `'/'`, rejecting any segment `== ".."` while permitting literal substrings like `"app..data"`), and contains no backslash.
     - `pub fn resolve_config_path(xdg_config_home: Option<&str>, home: Option<&str>) -> Result<ConfigLocation, ConfigPathError>`:
       - `Some(xdg)` when `!xdg.is_empty()` -> must satisfy `is_valid_abs_path(xdg)`, else `Err(InvalidXdgConfigHome)`; returns `<xdg>/noko/config.toml` with `ConfigPathSource::Xdg` (never falling back to `home` when `xdg` is non-empty and invalid).
       - `None | Some("")` -> requires `home` to be `Some(h)` with `is_valid_abs_path(h)`, else `Err(MissingOrInvalidHome)`; returns `<home>/.config/noko/config.toml` with `ConfigPathSource::Home`.
     - `pub fn resolve_runtime_paths(home: &str, cfg: Option<&ConfigFile>) -> Result<ResolvedRuntimePaths, ConfigPathError>`:
       - Validates `is_valid_abs_path(home)`.
       - Computes exact defaults matching `design-docs/specs/design-config-db-workflows.md` (§2.1, §2.3, §2.4): `database = <home>/.noko/nokoapp/sessions/runtime-message-log.sqlite`, `artifact_root = <home>/.noko/nokoapp/artifacts`, `event_root = <home>/.noko/nokoapp/events`, `web_auth_root = <home>/.noko/web-auth`, optional tools/url/container `None`.
       - Validates every present override path via `is_valid_abs_path`, validates `plugin_catalog_url` scheme (`https://` or `http://127.0.0.1` / `http://localhost` / `http://[::1]`), validates `default_container.runtime` if present (`docker | podman | apple-container`).
       - Strictly ignores any ad-hoc environment variables (takes no `EnvMap` parameter).

## 4. Key Pitfalls & What Not To Do

- Do NOT fall back to `HOME` when `XDG_CONFIG_HOME` is non-empty and invalid (e.g., `"relative/dir"` or `"/tmp/../etc"`): it MUST fail closed with `InvalidXdgConfigHome`.
- Do NOT reject legitimate path segments containing `".."` as a substring (e.g., `"/tmp/app..data/noko.sqlite"`); check segment equality `segment == ".."`, matching D39 §2.1 and §4.2.
- Do NOT silently coerce empty string `""` in a `[paths]` field to the default unless explicitly cleared via `config set` semantics; an explicit `""` in a parsed `ConfigFile` path field must fail `is_valid_abs_path`.
- Do NOT strip trailing slashes inconsistently when joining `noko/config.toml`: normalize trailing `'/'` cleanly via `PathBuf::from(base).join("noko").join("config.toml")`.

## 5. Test Cases

- `xdg = Some("/tmp/xdg"), home = Some("/Users/alice")` -> `Ok(ConfigLocation { path: "/tmp/xdg/noko/config.toml", source: Xdg })`.
- `xdg = None, home = Some("/Users/alice")` -> `Ok(ConfigLocation { path: "/Users/alice/.config/noko/config.toml", source: Home })`.
- `xdg = Some(""), home = Some("/Users/alice")` -> `Ok(ConfigLocation { path: "/Users/alice/.config/noko/config.toml", source: Home })`.
- `xdg = Some("relative/xdg"), home = Some("/Users/alice")` -> `Err(InvalidXdgConfigHome(_))` (no fallback to `HOME`).
- `xdg = Some("/tmp/../escape"), home = Some("/Users/alice")` -> `Err(InvalidXdgConfigHome(_))`.
- `xdg = None, home = None` or `home = Some("relative")` -> `Err(MissingOrInvalidHome)`.
- `resolve_runtime_paths("/Users/alice", None)` -> `database = "/Users/alice/.noko/nokoapp/sessions/runtime-message-log.sqlite"`, `artifact_root = "/Users/alice/.noko/nokoapp/artifacts"`, `event_root = "/Users/alice/.noko/nokoapp/events"`, `web_auth_root = "/Users/alice/.noko/web-auth"`.
- `resolve_runtime_paths` with relative or `..`-segment path in `database` / `artifact_root` / `event_root` / `web_auth_root` / `git_executable` / `voice_helper_path` -> `Err(InvalidAbsolutePath { .. })`.
- `resolve_runtime_paths` with `"/tmp/app..data/noko.sqlite"` -> `Ok` (substring `..` allowed).
- `resolve_runtime_paths` with invalid `default_container.runtime = Some("rkt")` -> `Err(InvalidDefaultContainer(_))`.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-01-config-paths-core" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-01-config-paths-core/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-cliargs -E 'test(config_paths)'` — all unit tests pass with exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-01-config-paths-core" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-01-config-paths-core/build" mise exec -- cargo clippy -p noko-cliargs --all-targets -- -D warnings` — exit `0`, zero warnings.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko-cliargs -- --check` — exit `0`.

## 7. Completion Criteria

- [x] `crates/foundation/noko-cliargs/src/config_paths.rs` implemented and exported in `src/lib.rs`.
- [x] Zero `std::env` or filesystem calls in `config_paths.rs`.
- [x] All unit tests in §5 pass under scoped nextest, clippy `-D warnings`, and `cargo fmt --check`.
- [x] File length `< 1000` lines.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 1)

- **Blocker addressed**: Reconciled `paths.web_auth_root` default mismatch between `impl-plans/active/d39-01-config-paths-core.md` (`<home>/.noko/nokoapp/web-auth`) and the accepted design `design-docs/specs/design-config-db-workflows.md` (§2.1, §2.3, §2.4: `<home>/.noko/web-auth`).
- **Decision**: The accepted design is authoritative. Updated §3 and §5 so `resolve_runtime_paths` defaults `web_auth_root` to `<home>/.noko/web-auth` (while `database`, `artifact_root`, and `event_root` default under `<home>/.noko/nokoapp/...`). No write-path changes required; aligned with `d39-05-lean-formal-specs` (`ConfigPaths.lean`).

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Blocker addressed**: Scoped `cargo nextest` and `cargo clippy` stalled in sleeping `sccache` clients (`exit 130`), and Cargo generated outputs require an authorized plan-disjoint artifact root.
- **Decision**: Authorized disjoint `target/d39-build/d39-01-config-paths-core` in both `writePaths` and `artifactRoots`. Updated §6 verification commands to set `NOKO_SCCACHE=0` (using `mise.toml`'s documented `RUSTC_WRAPPER=""` bypass for sandboxed runs), `CARGO_TARGET_DIR="$PWD/target/d39-build/d39-01-config-paths-core"`, and `CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-01-config-paths-core/build"` so compilation runs directly via `rustc` without `sccache` and writes all generated build artifacts strictly inside this plan's authorized artifact root. Keep verification logs under `tmp/d39-config-only-db-workflows/d39-01-config-paths-core/`.

## Progress Log

- 2026-12-12: Implemented the pure locator and runtime path resolver, overrides, URL/runtime validation, and unit tests. Scoped nextest and clippy stalled in sccache and were interrupted (exit 130); fmt check passed (exit 0). Behavioral verification remains pending. Review and finalization remain downstream.
- 2026-12-12: Corrected two clippy warnings and reran the amended scoped gates: nextest passed 4 tests, clippy and fmt passed. Review and finalization remain downstream.
