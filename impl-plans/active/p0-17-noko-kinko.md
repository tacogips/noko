# IMPL-00B Wave 3: noko-kinko Implementation Plan

**Plan ID**: `p0-17-noko-kinko`
**Status**: In Progress (implementation complete; review pending)
**Parent Umbrella**: `impl-plans/active/p0-foundation-sqlite-process.md`
**Depends On**: `p0-08-workspace-deps-scaffolds`, `p0-10-noko-procrun`
**Design Reference**: `design-docs/specs/architecture.md` (§§3.1, 5.2, 7.1); `design-docs/specs/design-verification-cutover.md` (`P7`); read-only reference `/Users/taco/gits/tacogips/vemna/internal/kinko/{kinko.go,errors.go,kinko_test.go}` (verified against `kinko 0.1.8`..`0.1.11`)

---

## 1. Intent, Context, and Ownership

Implement `crates/foundation/noko-kinko`, the `kinko` secret-store subprocess client built on `noko-procrun::ProcessRunner` and `noko-redact::Redactor`, enforcing pre-spawn key and newline-in-value injection guards (`P7`), stdin-only secret transport (never argv), stderr secret redaction, and source-backed `kinko 0.1.11` exit-code/marker classification (`IMPL-00B-DESIGN-07`).

`Cargo.toml` (`[lints] workspace = true`, `unsafe_code = "forbid"`; deps: `noko-procrun`, `noko-redact`, `chrono`, `thiserror`, `tokio-util`) and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p0-08-workspace-deps-scaffolds`), and `noko-procrun` is completed by Wave 2 (`p0-10-noko-procrun`). This worker touches ONLY `crates/foundation/noko-kinko/{src,tests}` and its own Progress Log.

### Write Ownership

- **writePaths**: `crates/foundation/noko-kinko/src`, `crates/foundation/noko-kinko/tests`, `impl-plans/active/p0-17-noko-kinko.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT touch `Cargo.toml`, `Cargo.lock`, `mise.toml`, `AGENTS.md`, `formal/NokoSpec/`, `/Users/taco/gits/tacogips/vemna`, `/Users/taco/gits/tacogips/riela`, or any other crate.
- NEVER place secret values in `CommandSpec.args` (visible in `ps`).
- NEVER spawn `ProcessRunner::run` when key or value validation fails (zero runner invocations on invalid input).
- NEVER include raw secret values in any error variant or `Display`/`Debug` output.
- NEVER use `unsafe` (`unsafe_code = "forbid"`) or ambient `std::env` reads in `src/`.

---

## 2. Repository Patterns to Follow

- Verified `kinko 0.1.11` CLI vectors, pre-spawn validation, and exact exit-code/stderr classification (read-only reference): `/Users/taco/gits/tacogips/vemna/internal/kinko/kinko.go:59-223`, `/Users/taco/gits/tacogips/vemna/internal/kinko/kinko_test.go:32-292`.
- `ProcessRunner`, `CommandSpec`, `RunResult`, `ProcrunError`, `TerminationProfile`: `crates/foundation/noko-procrun/src/{lib.rs,command.rs,error.rs}`.
- Secret scrubbing: `noko_redact::Redactor` (`crates/foundation/noko-redact/src/lib.rs:14-80`).
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (every `.rs` file strictly `< 1000` lines).

---

## 3. Deliverables and Module Specifications

Files: `crates/foundation/noko-kinko/src/{lib.rs,error.rs}` and tests under `crates/foundation/noko-kinko/tests/`.

1. **`error.rs`**:
   - `#[derive(Debug, thiserror::Error)] pub enum KinkoError`:
     - `NotFound`
     - `NotInstalled`
     - `Locked`
     - `PermissionDenied`
     - `Unavailable(String)` (vault load failure such as `kinko 0.1.11` exit 13 `"Failed to load vault."`)
     - `InvalidKey` (empty, leading `-`, `=`, whitespace/control chars `<= 0x20`, or `0x7f`; never echoes key/value)
     - `InvalidValue` (empty, or contains `\n`, `\r`, or `\0`; never echoes secret!)
     - `OutputLimitExceeded` (`result.truncated == true`)
     - `CommandFailed { exit_code: i32, stderr: String }` (`stderr` MUST be scrubbed via `noko_redact::Redactor` with the active secret value registered before formatting)
     - `Process(#[from] ProcrunError)`
2. **`lib.rs`**:
   - `pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(15);`
   - `pub const DEFAULT_OUTPUT_LIMIT: u64 = 1 << 20;` (1 MiB)
   - `pub struct KinkoClient`: holds `executable: PathBuf`, `runner: Arc<dyn ProcessRunner>`, `default_timeout: Duration`, optional `profile: Option<String>`, optional `redactor: Redactor`, `output_limit: u64`.
   - Constructors: `KinkoClient::new(executable: PathBuf, runner: Arc<dyn ProcessRunner>) -> Self` plus builders `with_timeout`, `with_profile`, `with_redactor`, `with_output_limit`.
   - Pre-spawn validation (runs BEFORE any `runner.run(...)` call — zero spawns on failure!):
     - `validate_key(key: &str) -> Result<(), KinkoError>`: rejects empty `""`, `key.starts_with('-')`, or any char `c` where `c == '=' || c <= ' ' || c == '\x7f'`.
     - `validate_value(value: &str) -> Result<(), KinkoError>` (`P7`, `IMPL-00B-DESIGN-07`): rejects empty `""` or any `\n`, `\r`, or `\0` byte on **both** `set_key` and `set`.
     - Scope validation on `set(scope, ...)`: if non-empty, rejects leading `'-'` or NUL/newline.
     - Executable validation: if `!self.executable.is_absolute()` -> returns `Err(KinkoError::NotInstalled)` with zero spawns.
   - Public async operations (all use `TerminationProfile::TerminateGroup` so a killed `kinko` can clean up its vault lock, `deadline = Some(Utc::now() + self.default_timeout)`, `output_limit = Some(self.output_limit)`):
     - `pub async fn get(&self, key: &str, cancel: CancellationToken) -> Result<String, KinkoError>`: args `["get", key, "--reveal", "--force", ...]` (no stdin); trims surrounding ASCII whitespace (`' '`, `'\t'`, `'\r'`, `'\n'`) from stdout.
     - `pub async fn set_key(&self, key: &str, value: &str, cancel: CancellationToken) -> Result<(), KinkoError>`: validates `key` and `value`; args `["set-key", key, "--confirm=false", ...]`; `stdin = Some(value.as_bytes().to_vec())` (NEVER in args!).
     - `pub async fn set(&self, scope: &str, key: &str, value: &str, cancel: CancellationToken) -> Result<(), KinkoError>`: validates `scope` (when non-empty), `key`, and `value`; args `["set", "--force"]` plus `["--path", scope]` when `!scope.is_empty()` (plus `--profile` if configured); `stdin = Some(format!("{key}={value}\n").into_bytes())` (NEVER in args!).
     - `pub async fn delete(&self, key: &str, cancel: CancellationToken) -> Result<(), KinkoError>`: args `["delete", key, "--yes", ...]` (NEVER passes `--all`).
   - **Source-backed `kinko 0.1.11` error & exit-code classification** (traced directly to `/Users/taco/gits/tacogips/vemna/internal/kinko/kinko.go:164-199` and `kinko_test.go:165-242`, verified against `kinko 0.1.8`..`0.1.11`):
     - Runner `ProcrunError::Launch(io_err)`: `ErrorKind::NotFound` -> `KinkoError::NotInstalled`; `ErrorKind::PermissionDenied` -> `KinkoError::PermissionDenied`; other -> `KinkoError::Process(err)`.
     - `result.truncated == true` -> `KinkoError::OutputLimitExceeded`.
     - `result.exit_code == 0 && !result.signaled` -> `Ok`.
     - Let `marker = String::from_utf8_lossy(&result.stderr).trim()` (exact single-line case-sensitive trim match so unrelated errors mentioning words like `"locked"` as a substring are never misclassified!):
       - `(op == "get" || op == "delete") && exit_code == 1 && marker == "secret not found"` -> `KinkoError::NotFound`.
       - `exit_code == 1 && marker == "locked"` -> `KinkoError::Locked`.
       - `exit_code == 12 && marker == "Vault mutation in progress."` -> `KinkoError::Locked`.
       - `exit_code == 13 && marker == "Failed to load vault."` -> `KinkoError::Unavailable("vault could not be loaded".into())`.
       - `exit_code == 10 && marker == "password verification failed"` -> `KinkoError::PermissionDenied`.
       - All other non-zero or signaled exits -> `KinkoError::CommandFailed { exit_code: result.exit_code, stderr: scrubbed_stderr }` where `scrubbed_stderr` is produced by a `noko_redact::Redactor` cloned from `self.redactor` with the active `value` (when present) registered as a secret so neither the active secret nor any registered secret can leak into `CommandFailed.stderr`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - `IMPL-00B-DESIGN-07`: Both `set_key` AND `set` MUST reject values containing `\n`, `\r`, or `\0` BEFORE calling `runner.run` (assert `calls == 0` on mock runner!).
  - Exact `(exit_code, trimmed_stderr)` pairing matters (from `vemna/internal/kinko/kinko_test.go:180-203`): `"secret not found"` on `set-key`/`set` or with exit code `2` MUST NOT map to `NotFound`; `"the vault is locked"` or `"Locked"` or `"warning\nlocked"` MUST NOT map to `Locked`; `"Vault mutation in progress."` with exit code `13` (not `12`) MUST map to `CommandFailed`, not `Locked`!
  - `CommandFailed.stderr` MUST scrub the secret value via `noko-redact` even when `kinko` echoes it on stderr!
  - `delete` MUST NEVER pass `--all`.
- **Test cases (input -> expected, using counting mock `ProcessRunner`)**:
  - **Pre-spawn invalid key guards (`calls == 0`)**: `""`, `"-flag"`, `"--all"`, `"A=B"`, `"a b"`, `"a\nb"`, `"a\0b"` on `get`, `set_key`, `set`, `delete` -> `Err(KinkoError::InvalidKey)` and `mock.calls() == 0`.
  - **Pre-spawn newline/NUL/empty value guards (`IMPL-00B-DESIGN-07`, `P7`, `calls == 0`)**: `"line1\nline2"`, `"line1\rline2"`, `"a\0b"`, `""` on BOTH `set_key("KEY", val)` AND `set("/scope", "KEY", val)` -> `Err(KinkoError::InvalidValue)` and `mock.calls() == 0`.
  - **Valid stdin-only secret delivery**: `set_key("wrike.oauth", "super-secret-token-123")` -> args `["set-key", "wrike.oauth", "--confirm=false"]`, `stdin == Some(b"super-secret-token-123")`, secret absent from every arg; `set("/home/user", "X_GW_TOKEN", "super-secret-token-123")` -> args `["set", "--force", "--path", "/home/user"]`, `stdin == Some(b"X_GW_TOKEN=super-secret-token-123\n")`, secret absent from every arg.
  - **`get` whitespace trimming**: stdout `" \tsecret-val\r\n"` -> `Ok("secret-val")`.
  - **Source-backed `kinko 0.1.11` exit-code classification**:
    - `(get, 0, "")` -> `Ok`; `(set-key, 0, "locked")` -> `Ok` (exit 0 ignores stderr).
    - `(get, 1, "secret not found\n")` and `(delete, 1, " \tsecret not found\r\n")` -> `Err(NotFound)`.
    - `(set-key, 1, "secret not found\n")` and `(get, 2, "secret not found\n")` -> `Err(CommandFailed { .. })` (NOT `NotFound`).
    - `(get, 1, "locked\n")` and `(set-key, 1, "locked\n")` -> `Err(Locked)`.
    - `(set-key, 12, "Vault mutation in progress.\n")` -> `Err(Locked)`; `(set-key, 13, "Vault mutation in progress.\n")` -> `Err(CommandFailed { exit_code: 13, .. })`.
    - `(delete, 13, "Failed to load vault.\n")` -> `Err(Unavailable(_))`; `(delete, 1, "Failed to load vault.\n")` -> `Err(CommandFailed { exit_code: 1, .. })`.
    - `(delete, 10, "password verification failed\n")` -> `Err(PermissionDenied)`.
    - Substring/case/multiline controls: `(get, 1, "the vault is locked\n")`, `(get, 1, "Locked\n")`, `(get, 1, "warning\nlocked\n")` -> `Err(CommandFailed { exit_code: 1, .. })`.
    - Launch errors: `ProcrunError::Launch(NotFound)` -> `Err(NotInstalled)`; `ProcrunError::Launch(PermissionDenied)` -> `Err(PermissionDenied)`.
  - **Stderr redaction via `noko-redact`**: mock returns exit `1` with stderr containing `"error near super-secret-token-123"` during `set_key("KEY", "super-secret-token-123")` -> `CommandFailed { exit_code: 1, stderr }` contains `"[REDACTED]"` and does NOT contain `"super-secret-token-123"`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-kinko --lib --locked` -> library compiles cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-kinko -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-kinko --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-kinko --locked` -> all zero-spawn validation, stdin-only, redaction, and source-backed `kinko 0.1.11` exit-code tests pass.

### Completion Criteria

- [x] `noko-kinko` (`lib`, `error`) implemented with `unsafe_code = "forbid"` and zero `std::env` in `src/`
- [x] Pre-spawn key AND newline-in-value guards (`P7`, `IMPL-00B-DESIGN-07`) reject invalid inputs with zero `ProcessRunner` calls
- [x] Valid secrets streamed strictly over `stdin`, stderr scrubbed via `noko-redact`, and source-backed `kinko 0.1.11` exit-code classification verified
- [x] Every file strictly `< 1000` lines; check `--lib`, fmt, clippy `-D warnings`, and nextest `--locked` exit `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored against accepted `architecture.md` §3.1 (`IMPL-00B-DESIGN-07`), `p0-foundation-sqlite-process.md`, `P7`, and verified read-only reference `/Users/taco/gits/tacogips/vemna/internal/kinko/{kinko.go,kinko_test.go}` (`kinko 0.1.8`..`0.1.11`).
- Pending Wave 3 execution after `p0-08-workspace-deps-scaffolds` and `p0-10-noko-procrun`.

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented the scoped client, validation, exact exit markers, stdin transport, redaction and counting-mock regressions. Short and whitespace-only active secrets are scrubbed; unrepresentable timeouts fail before spawn.
- Scoped check, fmt, clippy and nextest passed; nextest ran 5 tests (5 passed). Complete logs: `tmp/impl-00b-p0-foundation-part-b/p0-17-noko-kinko/final-{0,1,2,3}.log`.
- Formal integrity, adversarial and serial integration reviews remain downstream.
