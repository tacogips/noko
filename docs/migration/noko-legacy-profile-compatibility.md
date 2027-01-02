# Default config.toml discovery and editing alongside local profiles

Revised design for `noko config` default file compatibility (`Cli.config.path`, `Cli.config.show`, `Cli.config.init`, `Cli.config.validate`, `Cli.config.set`). Implementation waits for approval from an independent read-only review.

## Scope and historical baseline

This design recovers the historical Rust `noko config` file discovery, Stage B admission, validation, initialization, and single-key editing behavior from revision `a5e62e1a`. The reference sources are `a5e62e1a:crates/foundation/noko-cliargs/src/config_paths.rs`, `a5e62e1a:formal/NokoSpec/Foundation/ConfigPaths.lean`, `a5e62e1a:src/composition/config.rs`, and `a5e62e1a:src/commands/config.rs`.

All existing profile-mode behavior (`--profile-dir`, `--profile`, `--expected-revision`) in `odin/localconfig` and `odin/cmd/noko/local_main.odin` stays intact. Persisted profile formats, schema 1 JSON envelopes, exit codes, partial-flag rejections, and `--force` refusal in profile mode do not change. Noko uses Hako SQLite for database defaults and never uses Turso or direct provider SDKs.

Allowed files for implementation are `docs/migration/noko-legacy-profile-compatibility.md`, `odin/configtoml/`, `odin/cmd/noko/local_main.odin`, `odin/cmd/noko/local_args.odin`, `odin/cmd/noko/config_file_darwin.odin`, `odin/cmd/noko/config_file_darwin_test.odin`, `odin/operator/tests/check.py`, `tests/configtoml/`, and `mise.toml`. No other files or vendor pins are modified.

## Entry point and mode routing

`odin/cmd/noko/main.odin` line 427 already dispatches `noko config ...` to `local_main` in `odin/cmd/noko/local_main.odin` line 155. `main.odin` does not change.

Inside `local_main`, mode selection for `group == "config"` follows three explicit rules before profile parsing runs.

1. Keep profile mode whenever `args` contains any profile-mode flag (`--profile-dir`, `--profile`, or `--expected-revision`, including attached `=` forms). This preserves partial-flag exit 2 (`noko config path --profile dev`, `noko config path --profile-dir ROOT`), `--force` rejection in profile mode, and every existing `verify:localconfig` check.
2. Keep exact help forms (`noko config --help`, `noko config -h`, and `noko config <sub> --help|-h` with no extra arguments) routed through `local_main` and `HELP_CONFIG` in `odin/cmd/noko/local_args.odin`. `HELP_CONFIG` still starts with `usage: noko ` so `odin/operator/tests/check.py` stays green, and it documents both default `config.toml` mode and explicit `--profile-dir`/`--profile` mode. Help stays offline and effect-free.
3. Keep empty `noko config` and unknown subcommands routed through `local_main` so they exit 2 without touching the filesystem.

When `group == "config"` has a known subcommand (`path`, `show`, `init`, `validate`, `set`), is not exact help, and carries no profile-mode flag, `config_file_selected(args)` returns true and `local_main` delegates to `config_file_main(args)` in `odin/cmd/noko/config_file_darwin.odin`. That thin shim parses the command flags, reads `XDG_CONFIG_HOME` and `HOME` from the process environment, calls `odin/configtoml`, writes stdout/stderr, and returns the exit code.

## Package architecture and memory ownership

Create a new standalone package `odin/configtoml/` so `odin/localconfig` does not bloat and `local_main.odin`'s fixed 8 KiB `Builder` is never stretched for 1 MiB TOML documents.

| File | Role |
| --- | --- |
| `odin/configtoml/types.odin` | Typed enums, config structs, allowlist constants, error kinds |
| `odin/configtoml/locator.odin` | Pure `is_valid_abs_path`, `resolve_config_path`, `resolve_runtime_paths`, URL and container validators |
| `odin/configtoml/toml.odin` | Pure strict TOML parser, section-preserving table representation, canonical TOML and JSON renderers |
| `odin/configtoml/ops.odin` | Pure schema validation, default template rendering, allowlisted dotted-key mutation |
| `odin/configtoml/fs_darwin.odin` | Darwin POSIX `O_NOFOLLOW` private read, `lstat`/`fstat` admission, private parent creation, atomic 0600 write |
| `odin/configtoml/configtoml_test.odin` | Pure and isolated-temp Darwin unit tests |
| `odin/configtoml/proofs/ConfigToml.lean` | Core Lean 4 proofs of locator, URL, allowlist, and admission invariants |
| `odin/configtoml/configtoml.qnt` | Quint state machine for file-state transitions |
| `odin/configtoml/replay/` | Separate replay package driving public `odin/configtoml` procedures against Quint traces |

Dependency boundaries are verified with `.agents/skills/odin-package-design/scripts/deps.py`.

* `odin/configtoml` must forbid `odin/cmd`, `odin/localconfig`, `odin/runhost`, `odin/runstore`, `odin/aicli`, `odin/adapter`, `vendor/miko`, `vendor/hako`, `vendor/odin-graphql`, and `vendor/raven`.
* `odin/configtoml/replay` must require `odin/configtoml` and forbid `odin/cmd`, `odin/localconfig`, `odin/runhost`, and `vendor/miko`.
* `odin/cmd/noko` must require `odin/configtoml` and keep all existing `odin/localconfig` wiring intact.

Every allocation in `odin/configtoml` uses an explicit caller-supplied allocator or a scoped `mem.Dynamic_Arena` initialized inside the CLI shim or API call and destroyed via `defer` on every exit path. Dynamic byte buffers replace any fixed 8 KiB stack buffer so valid files up to 1 MiB render cleanly without truncation or memory leaks under `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`. Avoid Odin reserved words (`map`, `context`, `in`, `using`, `import`, `package`, `proc`, `struct`, `enum`, `union`, `distinct`) and Quint reserved words (`val`, `def`, `var`, `action`, `pure`, `type`, `set`, `init`) in identifiers and record fields.

## Pure locator and runtime path rules

The locator takes explicit `xdg_config_home` and `home` strings and never reads ambient environment variables itself.

* `is_valid_abs_path(p)` returns true only when `p` starts with `/`, contains no NUL byte (`\x00`), contains no backslash (`\`), and has no `..` component when split on `/`. A component such as `app..data` is valid.
* `join_path(base, suffix)` joins `base` and `suffix` with one `/` without doubling a trailing `/`.
* When `xdg_config_home` is present and non-empty, `resolve_config_path` validates it with `is_valid_abs_path`. Valid input yields `join_path(xdg, "noko/config.toml")` with `source = .Xdg`. Invalid input fails closed with `Invalid_Xdg_Config_Home` and CLI exit 2.
* When `xdg_config_home` is absent or empty, `resolve_config_path` validates `home` with `is_valid_abs_path`. Valid input yields `join_path(home, ".config/noko/config.toml")` with `source = .Home`. Missing or invalid `home` fails closed with `Missing_Or_Invalid_Home` and CLI exit 2.
* Commands that resolve `$HOME` defaults (`show`, `validate`, `init`, `set`) also require `home` to satisfy `is_valid_abs_path`, failing closed with exit 2 when `HOME` is missing or invalid even if `XDG_CONFIG_HOME` is valid.

Deterministic defaults anchored to `home` match the historical Rust paths.

* `paths.database` defaults to `$HOME/.noko/nokoapp/sessions/runtime-message-log.sqlite`
* `paths.artifact_root` defaults to `$HOME/.noko/nokoapp/artifacts`
* `paths.event_root` defaults to `$HOME/.noko/nokoapp/events`
* `paths.web_auth_root` defaults to `$HOME/.noko/web-auth`
* `plugin.catalog.url`, `plugin.catalog.registry_id`, `tools.git_executable`, `tools.voice_helper_path`, and `sandbox.default_container.{profile,runtime,image}` default to absent, and `plugin.catalog.keys` defaults to an empty list.

Ad-hoc environment variables never override these defaults.

## Stage B admission and schema validation

Stage B admission inspects `location.path` without creating any file or parent directory.

1. Run non-following `lstat` on `location.path`.
   * If `ENOENT` or `ENOTDIR` for a missing parent, return `Absent_Defaults` with the deterministic `$HOME` defaults and exit 0.
   * If the entry is a symlink, including a dangling symlink, return `Invalid(.Symlink_Or_Hardlink)`.
   * Any other `lstat` failure returns `Invalid(.Unreadable)`.
2. Verify every existing parent directory component does not traverse a symlink, then open `location.path` with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` and `fstat` the open descriptor.
   * Reject non-regular files or `st_nlink != 1` with `Invalid(.Symlink_Or_Hardlink)`.
   * Reject `st_uid != geteuid()` or `(st_mode & 0o7777) != 0o600` with `Invalid(.Insecure_Permissions)`.
   * Read up to `1024 * 1024 + 1` bytes. Reject files larger than 1 MiB or read errors with `Invalid(.Unreadable)`.
3. Validate strict UTF-8. Reject invalid bytes with `Invalid(.Invalid_Utf8)`.
4. Parse the document as TOML. Root must be a table. Reject syntax errors, duplicate keys, or non-table managed sections with `Invalid(.Toml_Syntax)`.
5. Strictly validate the four managed sections while preserving all unrelated top-level and nested sections (such as `[media.tools]`) unchanged.
   * `[paths]` accepts only string keys `database`, `artifact_root`, `event_root`, `web_auth_root`.
   * `[tools]` accepts only string keys `git_executable`, `voice_helper_path`.
   * `[plugin.catalog]` accepts only string keys `url`, `registry_id`, and string array `keys`. Unrelated keys under `[plugin]` stay preserved.
   * `[sandbox.default_container]` accepts only string keys `profile`, `runtime`, `image`. Unrelated keys under `[sandbox]` stay preserved.
   * Any unknown key inside one of the four managed sections fails with `Invalid(.Unknown_Field)`. Wrong value types fail with `Invalid(.Toml_Syntax)`.
6. Validate domain invariants on managed values.
   * Every present path override (`paths.*`, `tools.*`) must pass `is_valid_abs_path`, else `Invalid(.Invalid_Path)`.
   * `plugin.catalog.url` must have no whitespace, control characters, backslash, or `@` userinfo. `https://` requires a valid DNS name, valid IPv4 without leading-zero octets, or valid bracketed IPv6 (including IPv4-mapped tails) and optional port `0..=65535`. `http://` is restricted strictly to `localhost`, `127.0.0.1`, or IPv6 loopback (`::1`, `::0.0.0.1`), rejecting remote HTTP and `http://[::ffff:127.0.0.1]/`. Failure returns `Invalid(.Invalid_Url)`.
   * `sandbox.default_container.profile` and `image` must be non-empty without whitespace. `sandbox.default_container.runtime` must be `apple-container`, `docker`, or `podman`. Failure returns `Invalid(.Invalid_Default_Container)`.
   * Resolved `database` must have a non-root parent and a filename, and if `lstat` succeeds must not be a directory. Resolved `artifact_root`, `event_root`, and `web_auth_root` must not be `/`. Resolved `artifact_root` and `event_root`, if `lstat` succeeds, must not be regular files. Failure returns `Invalid(.Invalid_Path)`.

## Subcommand contracts

Every subcommand supports both `--output VAL` and `--output=VAL`. Duplicate `--output`, missing option values, invalid output formats, or unexpected flags exit 2 without touching disk and without echoing secrets.

| Subcommand | Flags | Default output | Exit codes |
| --- | --- | --- | --- |
| `path` | `--output text\|json` | `text` | `0` ok, `1` JSON and the path cannot be inspected, `2` usage or invalid locator |
| `validate` | `--output text\|json` | `text` | `0` absent or valid, `1` invalid, `2` usage or invalid locator |
| `show` | `--effective`, `--output toml\|json` | `toml` | `0` ok, `1` invalid or unreadable, `2` usage or invalid locator |
| `init` | `--force`, `--output text\|json` | `text` | `0` written, `1` exists or inadmissible or I/O error, `2` usage or invalid locator |
| `set` | `<key> <value> [--output text\|json]` | `text` | `0` updated, `1` corrupt existing or write failure, `2` usage or invalid key/value |

Exact output shapes match `a5e62e1a:src/commands/config.rs`.

* `path` runs the locator. Text prints `<path>\n` without inspecting it. JSON also runs a non-following `lstat`, so a corrupt or loose file still exits 0. `exists` is false only for `ENOENT` or `ENOTDIR` and true for any name, a dangling link included. Any other inspection error exits 1 with no stdout. JSON prints `{"path":"...","source":"xdg"|"home","exists":true|false}\n`.
* `validate` runs Stage B admission. On valid or absent, text prints `valid: <path>\n` or `valid (using defaults; <path> does not exist)\n`, and JSON prints `{"valid":true,"path":"...","source":"...","exists":...,"errors":[]}\n`. On invalid, text writes the error to stderr, and JSON writes `{"valid":false,"path":"...","source":"...","exists":...,"errors":[{"kind":"...","path":"...","message":"..."}]}\n` to stdout and exits 1.
* `show` requires Stage B admission to succeed, else writes the error to stderr and exits 1. With `--effective`, both `toml` and `json` render the admitted `RuntimeConfig` (`paths` with nested `default_container`, and `plugin_catalog`). Without `--effective` and when absent, `toml` prints `# <path> does not exist; using defaults\n` and `json` prints `{"path":"...","exists":false,"config":{}}\n`. Without `--effective` and when present, `toml` outputs the validated persisted TOML text and `json` renders the parsed TOML document as JSON.
* `init` renders the default template with `[paths]` anchored to `$HOME` and calls atomic 0600 write.
  * Parent directories are created privately (`0700`) while refusing symlink or wrong-owner parents.
  * On the pinned parent directory descriptor, `fstatat(..., AT_SYMLINK_NOFOLLOW)` inspects `config.toml`. If present and not a regular single-link file owned by `geteuid()`, `init` refuses with `inadmissible_target` even when `--force` is set, leaving any symlink and its target untouched.
  * If present as an owner-owned single-link regular file and `--force` is false, `init` refuses with `already_exists`.
  * If absent, or present as an owner-owned single-link regular file (including corrupt TOML or loose 0644 mode) with `--force` true, `init` creates a unique `0600` temp file in the same parent directory (`O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC`), writes all bytes, `fsync`s the temp file, `renameat`s it into `config.toml`, and `fsync`s the parent directory.
  * Text prints `initialized <path>\n` on success or stderr on failure. JSON prints `{"initialized":true,"path":"...","source":"...","forced":...}\n` on success or `{"initialized":false,"path":"...","error":"already_exists"|"inadmissible_target"|"io_error"|"busy"|"write_unconfirmed","message":"..."}\n` on failure. `write_unconfirmed` is the one failure where `config.toml` already holds the new bytes: the directory sync or the guard release failed after the rename. It is not retried.
  * `init` and `set` take an exclusive guard on the parent directory with nonblocking attempts for at most 10 seconds, then fail with `busy` and change nothing. A failed close of the synced temp file stops before the rename.
* `set` accepts only the 10 allowlisted dotted keys.
  1. `paths.database`
  2. `paths.artifact_root`
  3. `paths.event_root`
  4. `paths.web_auth_root`
  5. `plugin.catalog.url`
  6. `tools.git_executable`
  7. `tools.voice_helper_path`
  8. `sandbox.default_container.profile`
  9. `sandbox.default_container.runtime`
  10. `sandbox.default_container.image`
* `set` rejects unknown keys with exit 2 (`invalid_value` in JSON). It runs Stage B admission on the existing file first. An `Invalid` existing file is refused with exit 1 (`config_error` in JSON) without touching disk. An absent file starts from an empty TOML table, while a valid file loads its parsed table preserving all unrelated sections and keys.
* Clearing with an empty value `""` is rejected with exit 2 for the four required `paths.*` keys and removes the key for the six optional keys (`plugin.catalog.url`, `tools.*`, `sandbox.default_container.*`).
* After mutating the in-memory table, `set` renders the TOML and runs full `parse_and_validate_toml` before writing anything. Any validation error exits 2 (`invalid_value` in JSON) and leaves disk untouched. Valid output is written via atomic 0600 write.
* A write failure before the rename is `config_error` in JSON. A replaced file that could not be confirmed is `write_unconfirmed`, as for `init`.
* On success, text prints `updated <key> in <path>\n` and JSON prints `{"updated":true,"key":"...","path":"...","effective":{...}}\n`.

## Formal proofs and Quint replay

`odin/configtoml/proofs/ConfigToml.lean` ports `a5e62e1a:formal/NokoSpec/Foundation/ConfigPaths.lean` and extends it to cover allowlist and admission safety using core Lean 4 only. No `sorry`, `admit`, `native_decide`, or new `axiom` is allowed.

Proved theorems cover five properties.

1. Locator precedence and fail-closed rejection (`xdg_takes_precedence_over_home`, `empty_or_none_xdg_uses_home`, `relative_xdg_fails_closed`, `missing_home_fails_closed`, `invalid_home_fails_closed`).
2. Runtime path validation and ad-hoc env noninterference (`relative_config_path_rejected`, `adhoc_env_noninterference`).
3. Catalog URL policy checks matching every historical loopback, IPv4, IPv6, and host-confusion case.
4. Allowlist and optional-key clearing rules proving only the 10 allowlisted keys are accepted and none of the four required `paths.*` keys can be cleared.
5. Admission and overwrite safety proving symlinks, hardlinks, wrong owners, permissive modes, invalid UTF-8, and unknown managed fields never admit as `Valid`, and `init --force` never overwrites an inadmissible target.

Lean proves these pure decision functions. Kernel `O_NOFOLLOW`, atomic `renameat`, and `fsync` durability are OS assumptions verified by native Darwin tests rather than Lean axioms.

`odin/configtoml/configtoml.qnt` models the concrete file-state machine across `absent`, `valid`, `corrupt`, `loose`, and `symlink` states with a tracked symlink target value and operations `path`, `validate`, `show`, `init_no_force`, `init_force`, `set_valid`, `set_clear_optional`, `set_clear_required`, `set_invalid`, plus external faults (`ext_corrupt`, `ext_chmod_loose`, `ext_symlink`). Fixed-seed deterministic traces cover reachability of every state and transition without weakening any invariant.

`odin/configtoml/replay/` replays the generated Quint witnesses through the real public `odin/configtoml` procedures against isolated temp directories and checks exact state, exit-class, mode `0600`, and symlink-target preservation at every step. A targeted negative control (a mutant that allows `init --force` to overwrite a symlink or allows `admit` to accept `0644`) must fail the replay check.

## Test plan and mise gate

Update `odin/operator/tests/check.py` line 1334 to replace bare `["config", "path"]` with partial-profile rejection `["config", "path", "--profile", "dev"]`. All other assertions in `odin/operator/tests/check.py` stay unchanged.

Add `odin/cmd/noko/config_file_darwin_test.odin` for shim routing and argument parsing tests, plus `tests/configtoml/` for offline isolated-HOME integration tests against both `-o:none` and `-o:speed` `noko` binaries. All temp files and fixtures live strictly under the private run root (`$RAVEN_RUN_DIR` or `scripts/odin_paths.py`). Tests never read or write the real user `$HOME`, never access network endpoints or external services, and verify ambient secret canaries never appear in stdout or stderr.

Add `[tasks."verify:legacy-profile"]` to `mise.toml` and include `"verify:legacy-profile"` in `tasks.test.depends` without altering any existing task. `verify:legacy-profile` depends only on genuine prerequisites (`["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls"]`) and does not duplicate `verify:localconfig` or `verify:discovery` as dependencies. It uses `scripts/noko_artifact.py build --` for verified `-o:speed` compiler reuse when an artifact session is active.

`verify:legacy-profile` executes six checks in order.

1. Package boundary checks via `.agents/skills/odin-package-design/scripts/deps.py` for `odin/configtoml`, `odin/configtoml/replay`, and `odin/cmd/noko`.
2. Proof check guarding against `sorry|admit|native_decide|^axiom` and running `.raven/raven lean prove odin/configtoml/proofs/ConfigToml.lean`.
3. Quint typecheck, fixed-seed witness generation, production replay through `odin/configtoml/replay`, and the negative-control mutant check.
4. Native Odin unit tests for `odin/configtoml` and `odin/cmd/noko` in both `-o:none` and `-o:speed` with `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1`.
5. Build both `-o:none` and `-o:speed` `noko` binaries (using `scripts/noko_artifact.py build --` for reuse) and run `tests/configtoml/check.py` exercising all five `noko config` subcommands, persistence, refusal/error paths, unrelated section preservation, and profile-mode coexistence.
6. Run `odin/operator/tests/check.py` against the built binary to verify the updated line 1334 partial-profile rejection alongside root discovery.

Full integration runs `verify:localconfig`, `verify:discovery`, and `mise run test`.

## Implementation notes for review

* Each operation owns a growing `core:mem/virtual` arena. Large documents need no fixed buffers.
* `odin/configtoml/render.odin` holds the canonical renderers, apart from the reader in `toml.odin`.
* Writes require the `noko` directory to be owned by the user with mode exactly `0700`, as the historical private directory check did. Reads do not require it.
* Root owned `/var` and `/tmp` links are followed, as before. Other parent links are refused.
* TOML date-times render as strings in JSON. The historical output wrapped them in a private object.

## Explicit limitations

* The root discovery registry lists only the profile forms of `noko config`. `noko config --help` documents both forms.

* This change recovers the `noko config {path, show, init, validate, set}` command family and its `config.toml` file format on Darwin. Wiring other non-config subcommands to load `config.toml` at startup is outside this scope.
* Private file admission and atomic writes are implemented for Darwin POSIX (`fs_darwin.odin`). Non-Darwin targets are not implemented in this change.
* SQLite defaults point to the Hako SQLite path under `$HOME/.noko/nokoapp/sessions/runtime-message-log.sqlite`. Turso is not supported.
