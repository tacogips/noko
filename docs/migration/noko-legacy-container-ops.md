# Container storage diagnostics and runtime setup CLI

Design revision for the joined candidate at `87cbcbec` with the pinned Hako SQLite, odin-graphql, Soko and Miko submodules intact. Noko uses SQLite only and adds no Turso or new dependency. Independent Neon review must approve this contract before implementation begins. All acceptance checks remain open.

## Scope and historical baseline

The historical Rust baseline is `a5e62e1a`. This feature restores two public CLI operations with their historical names and semantics.

* `Cli.storage.container` mapped to `noko storage container`
* `Cli.setup.container` mapped to `noko setup container`

Historical anchors at `a5e62e1a` establish the contract.

* `crates/core/noko-surface/src/catalog_rows.rs` defines `storage.container` and `setup.container` with their exact CLI option lists.
* `src/commands/maintenance.rs` and `src/commands/maintenance/storage.rs` validate flags, dispatch `storage container` and map low storage status to exit 3.
* `src/commands/maintenance/storage_container.rs` coordinates policy, registry resolution, engine volume lookup, report generation and text or JSON rendering.
* `crates/services/noko-sandbox/src/container_storage.rs` owns `ContainerStoragePolicy`, `ContainerStorageReport`, `engine_volume`, `report`, `ensure_capacity` and `ensure_capacity_for_target`.
* `src/composition/execution/container.rs` loads layered `[container_storage]` policy from user config, project config and environment variables.
* `src/commands/sandbox.rs` parses and runs `noko setup container` and prints its usage text.
* `crates/services/noko-sandbox/tests/container_storage.rs`, `tests/integration/cli_maintenance.rs` and `tests/integration/cli_sandbox_container.rs` pin the behavioral expectations.

Current Odin anchors at `87cbcbec` define the integration boundary.

* `odin/cmd/noko/main.odin` dispatches `storage` to `storagecli.run` and `sandbox container` to `containercli.process_main`, with no `storage container` or `setup container` route.
* `odin/storagecli/run_darwin.odin` owns `run` and `run_compact` and must remain untouched to preserve `verify:packages` boundaries.
* `odin/containerregistry/resolve.odin` exports `resolve`, `resolution_text` and `Resolution.Apple_Not_Admitted`.
* `odin/containerregistry/store/` exports `load` and `read_root_file` for safe private reads under `$HOME/.noko`.
* `odin/containercli/config.odin` exports `parse_overrides` and `CONFIG_BYTES`.
* `odin/containercli/engine_darwin.odin` exports `valid_endpoint`, `DOCKER_ENDPOINT`, `ENDPOINT_MESSAGE`, `CONTEXT_MESSAGE` and `check_availability`. Because `engine_endpoint` and `find_runner` are `@(private)` in `odin/containercli` and `odin/containercli` is outside the allowed edit scope, the host adapter in `odin/cmd/noko/container_ops_darwin.odin` reuses the public `valid_endpoint`, `DOCKER_ENDPOINT` and `parse_overrides` APIs and implements local runner and endpoint lookup locally without modifying `odin/containercli`.

## Package boundaries and file ownership

Restrict edits to `docs/migration/noko-legacy-container-ops.md`, `odin/cmd/noko/main.odin`, `odin/cmd/noko/main_test.odin`, `odin/cmd/noko/container_ops_darwin.odin`, `odin/cmd/noko/container_ops_darwin_test.odin`, `odin/containerops/`, `tests/container_ops/` and the scoped `verify:container-ops` task entries in `mise.toml`. Keep `odin/storagecli`, `odin/containercli`, `odin/containerregistry`, `odin/operator` and all `vendor/` paths untouched.

* `odin/containerops` is a pure decision package with no OS, filesystem, process, network, provider, CLI host or database imports. It imports only core pure packages and `odin/containerregistry` for the shared `Runtime` type. It owns CLI argument parsing for both operations, `[container_storage]` TOML and environment policy parsing, capacity threshold evaluation, reclaim eligibility and action decisions, exit code mapping, platform setup plan rendering and deterministic JSON and text formatting.
* `odin/cmd/noko/container_ops_darwin.odin` owns the Darwin host boundary for `container_storage_main` and `container_setup_main`. It reads `$HOME/.noko` through `containerregistry/store`, reads optional project `<workspace>/.noko/config.toml` without following links, resolves the default target through `containerregistry.resolve`, resolves local Docker or Podman endpoints and executable runners, measures filesystem capacity via `statvfs`, runs bounded child processes with process-group cleanup and gates `--open-installer` behind explicit invocation.
* `odin/cmd/noko/main.odin` adds two exact dispatch branches before existing fallbacks.
  1. Match exact `len(args) >= 3 && args[1] == "storage" && args[2] == "container"` before the `storage` branch that calls `storagecli.run`, ignore SIGPIPE and exit with `container_storage_main(args[3:])`.
  2. Match exact `len(args) >= 3 && args[1] == "setup" && args[2] == "container"` before `aicli.process_main`, ignore SIGPIPE and exit with `container_setup_main(args[3:])`.
* Every other route including `noko storage --help`, `noko storage compact`, all Soko verbs, `noko sandbox container`, root help and `verify:discovery` stays unchanged.

Borrow argv and input slices only for the call lifetime. Copy retained strings into the caller allocator and expose a single destroy procedure for owned reports and parsed structs. Release file descriptors, pipes, temporary buffers and child processes on every normal and error exit. Never name Odin variables `foreign` or `distinct`. Check signed indices against bounds before conversion, keep lengths and offsets the same integer type and guard zero progress and short reads or writes.

## Public grammar for `noko storage container`

```text
noko storage container [--reclaim] [--keep-storage-mib N] [--working-dir PATH] [--output json|text]
```

Parse completely before touching the filesystem, config, registry or child processes.

* `-h` or `--help` prints bounded usage on stdout, leaves stderr empty and exits 0 without observation.
* Accept separate `--opt VAL` and nonempty attached `--opt=VAL` forms for `--keep-storage-mib`, `--working-dir` and `--output`. When repeated, the last value wins.
* `--reclaim` is a standalone boolean switch. Repetition is idempotent. Attached values such as `--reclaim=true` or `--reclaim=` are rejected.
* Reject positional arguments, unknown flags, short flags other than `-h`, missing option values, empty attached values and `--output` values other than `json` or `text`. Output defaults to `json`.
* `--keep-storage-mib N` requires `--reclaim` or exits 2 with `--keep-storage-mib requires --reclaim`.
* `N` must be a base-10 unsigned integer from `1` through `10485760` inclusive or exit 2 with `--keep-storage-mib must be between 1 and 10485760`.
* Every usage error writes one diagnostic line to stderr, writes nothing to stdout and exits 2.

## Storage policy, resolution and reclaim invariants

### Layered policy precedence

Start from defaults `minimum_free_mib = None`, `build_cache_budget_mib = None` and `command_timeout_seconds = 120`. Apply three layers in order so later layers override earlier ones.

1. Private user config `$HOME/.noko/config.toml` read through `containerregistry/store.read_root_file` up to `containercli.CONFIG_BYTES` (1 MiB). Missing file is absent. Unsafe ownership, permissions, symlinks, oversize or invalid TOML fails closed with exit 1.
2. Project config `<workspace>/.noko/config.toml` opened with `O_NOFOLLOW` on `.noko` and `config.toml`, regular file only, bounded to 1 MiB. Missing directory or file is absent. Symlinks, special files, oversize or invalid TOML fails closed with exit 1.
3. Environment variables `NOKO_CONTAINER_MIN_FREE_MIB`, `NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB` and `NOKO_CONTAINER_COMMAND_TIMEOUT_SECONDS`.

In `[container_storage]` tables and environment variables, `0` clears `minimum_free_mib` or `build_cache_budget_mib` to absent and resets `command_timeout_seconds` to `120`. Valid non-zero timeouts lie in `1 ..= 3600`. Negative integers, non-integers, out-of-range timeouts, duplicate `[container_storage]` headers or keys and malformed TOML fail closed with exit 1.

The workspace path is `--working-dir` when provided (resolved relative to cwd if not absolute) and otherwise the invocation cwd.

### Target resolution and honest Apple status

Load the registry snapshot from `$HOME/.noko` via `containerregistry/store.load` without creating directories, locks or files. Parse `[sandbox.default_container]` from the already-read private `config.toml` via `containercli.parse_overrides`. Resolve the default target via `containerregistry.resolve(&snapshot, "", false, overrides)`.

* When resolution returns `.Ok` for Docker or Podman, determine the local endpoint (`DOCKER_HOST` or `DOCKER_CONTEXT` local `meta.json` or `containercli.DOCKER_ENDPOINT` for Docker, `CONTAINER_HOST` for Podman) and validate it with `containercli.valid_endpoint`. Remote endpoints are refused without executing any process. Locate the runner from explicit `target.runner_path` or the first absolute `PATH` entry holding a regular executable file.
* When resolution returns `.Apple_Not_Admitted`, preserve that status honestly. Execute no Apple container binary, record `Apple container runtime is not admitted` in diagnostics, measure workspace capacity only and treat any reclaim target as unavailable.
* When no default container is configured, record `no container runtime found` in diagnostics and measure workspace capacity only.

### Capacity, usage and reclaim rules

Every runner invocation uses a clean environment containing only `HOME`, `PATH` and `XDG_RUNTIME_DIR`, a deadline clamped to `policy.command_timeout_seconds` (1 to 3600 seconds), a 1 MiB output ceiling per stream and process-group SIGKILL plus reaping on timeout, truncation or error.

1. Engine volume discovery runs `<runner> [--host|--url <endpoint>] info --format json` and extracts `DockerRootDir` (Docker) or `store.graphRoot` / `store.graphroot` (Podman). Reject relative paths. On macOS, if an absolute VM path does not exist on the host, substitute `HOME` as in historical `engine_volume`. If discovery fails, omit the engine capacity entry, set status to `unknown` unless already `low` and append `container data volume unavailable` with the reason.
2. Capacity inspection calls `statvfs` on `[engine_volume, workspace]` when an engine volume exists or `[workspace]` otherwise. Compute `available_bytes` with checked `u64` multiplication of `f_bavail` and `f_frsize`. Compare against `minimum_free_mib * 1024 * 1024` using overflow-safe `u128` arithmetic so large thresholds never wrap. Any volume below threshold sets status `low`. Any measurement failure sets status `unknown` unless already `low` and appends a diagnostic.
3. Runtime usage runs `<runner> [--host|--url <endpoint>] system df --format json`. Valid JSON populates `usage` with deterministically sorted object keys. Command or parse failures append a diagnostic without aborting the report.
4. Read-only invariant. When `--reclaim` is false, never invoke `builder prune` or any mutating command.
5. Reclaim gating. When `--reclaim` is true, compute effective budget `keep = cli_keep_storage_mib` or else `policy.build_cache_budget_mib`.
   * If no admitted Docker or Podman runner with a valid local endpoint is available (including no runtime and `Apple_Not_Admitted`), run no prune command and append `reclaim target unavailable`.
   * Else if `keep` is absent, run no prune command and append `reclaim skipped: set --keep-storage-mib, [container_storage] build_cache_budget_mib, or NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB`.
   * Else probe `<runner> [--host|--url <endpoint>] builder prune --help`. Only if the probe exits 0 and stdout contains `--keep-storage` may the host run `<runner> [--host|--url <endpoint>] builder prune --force --keep-storage <keep>MiB`. Otherwise run no prune and append `reclaim is unsupported for this runtime`.
   * Record `reclaim` as `{"success":true}` or `{"success":false}`. When prune runs, re-measure capacity on `[engine_volume, workspace]` and recompute `status` from the fresh measurements.

### Storage output and exit codes

Default JSON emits one compact newline-terminated object with sorted keys and escaped strings matching `ContainerStorageReport`. Fields are `status`, optional `runtime`, `policy` (`commandTimeoutSeconds` plus optional `minimumFreeMiB` and `buildCacheBudgetMiB`), `capacity` (`availableBytes` and `path`), optional `usage`, optional `builder`, optional `reclaim` and `diagnostics`.

Text mode (`--output text`) emits the exact historical `render_text` layout.

```text
Container storage: <status>
Runtime: <runtime>
Minimum free: <N> MiB
Build cache budget: <N> MiB
Command timeout: <N> seconds
<path>: <available_bytes> bytes available
Builder: <builder>
Runtime usage: <usage-json>
Reclaim: <reclaim-json>
<diagnostic>
```

Optional lines (`Runtime`, `Minimum free`, `Build cache budget`, `Builder`, `Runtime usage`, `Reclaim`) are omitted when absent.

Exit codes follow one deterministic rule after flushing output.

* Exit `2` for CLI usage errors (stderr only, empty stdout).
* Exit `3` when `report.status == "low"` (after writing the complete report).
* Exit `1` for config, registry, stream write errors or when `--reclaim` was requested and reclaim did not succeed (unavailable target, missing budget, unsupported runtime or failed prune) while status is not `low`.
* Exit `0` when the report writes cleanly, status is not `low` and either `--reclaim` was false or reclaim succeeded.

## Public grammar and behavior for `noko setup container`

```text
noko setup container [--dry-run | --print-script | --yes | --open-installer] [--output text|json]
```

Parse completely before any effect. `setup container` never creates `$HOME/.noko` or any state file.

* `-h` or `--help` prints `Usage: noko setup container [--dry-run | --print-script | --yes | --open-installer]` with a trailing newline to stdout, leaves stderr empty and exits 0.
* Mode switches `--dry-run`, `--print-script`, `--yes` and `--open-installer` are standalone boolean flags and are mutually exclusive. Selecting more than one exits 2.
* `--output` accepts `text` or `json` (separate or nonempty attached) and defaults to `text`.
* Reject duplicate options, unknown flags, attached boolean values, positional arguments and invalid `--output` values with exit 2 and usage on stderr.

Platform plan rendering is pure over the target platform enum.

* On macOS (`Darwin`), `runtime` is `apple-container` and `installer` is `https://github.com/apple/container/releases`.
* On other platforms (`Other`), `runtime` is `podman` and `installer` is `https://podman.io/docs/installation`.

The deterministic script text is three newline-terminated lines.

```text
# Install <runtime>
# Official installer: <url>
# No pinned installation command is available for this platform.
```

Execution and output follow strict mode rules.

* `--yes` always refuses with stderr `no pinned installation steps are available for this platform; use --open-installer`, empty stdout and exit 1. It runs no process.
* `--open-installer` is the only mode permitted to launch the platform opener (`/usr/bin/open` on Darwin, `/usr/bin/xdg-open` elsewhere) with the single fixed official URL argument. Non-zero exit or signal returns stderr `could not open installer` and exit 1. Production binaries include no fault switch or opener override. Host unit tests inject an opener callback in `container_ops_darwin_test.odin` and real-binary CLI tests never invoke `--open-installer` so external installers and GUI openers never run during testing.
* `--print-script` writes the raw script to stdout and exits 0 even if `--output json` is also passed.
* Default mode and `--dry-run` write compact sorted-key JSON `{"installer":"<url>","runtime":"<runtime>","script":"<plan>"}` plus newline when `--output json` is set, or the raw script text when `--output text` is set, and exit 0.

## Formal proofs, Quint model and replay

### Lean proof (`odin/containerops/proofs/ContainerOps.lean`)

Prove the core decision invariants with zero `sorry`, `admit`, `axiom` or `native_decide`.

1. Read-only safety. Whenever `reclaim_requested = false`, `decide_reclaim` returns `.Skip_Read_Only` and never authorizes a prune command.
2. Reclaim authorization soundness. `decide_reclaim` authorizes prune if and only if `reclaim_requested = true`, an admitted Docker or Podman target exists (excluding `.None` and `.Apple_Not_Admitted`), an effective positive keep budget exists and the `--keep-storage` help probe succeeded.
3. Capacity and exit soundness. Any volume strictly below the minimum threshold forces status `.Low`, `.Low` is never downgraded by `.Unknown` or `.Ok`, `.Low` always maps to exit `3` and any requested reclaim that does not succeed always maps to a non-zero exit code.
4. Setup exclusivity and safety. Valid setup commands carry at most one mode flag, `--yes` always maps to `.Refuse_No_Pinned_Installer` with exit `1`, only explicit `.Open_Installer` maps to `.Launch_Opener` and default, `.Dry_Run` and `.Print_Script` never authorize external execution.

### Quint model and production replay (`odin/containerops/model.qnt`, `odin/containerops/replay/`)

Model storage inspection, reclaim gating, capacity recheck and setup mode decisions in `odin/containerops/model.qnt`. Avoid Quint builtins `head`, `next` and `item` as identifiers and avoid `val` bindings after effects.

Require deterministic named witnesses covering all critical paths.

* Read-only ok, low and unknown capacity reports
* No configured runtime and `Apple_Not_Admitted` read-only and reclaim attempts
* Reclaim skipped when no budget is configured
* Reclaim refused when `--keep-storage` probe is unsupported
* Reclaim succeeding and recovering capacity from low to ok
* Reclaim failing or leaving capacity low
* Setup default, `--dry-run`, `--print-script` over `--output json`, `--yes` refusal, `--open-installer` authorization and conflicting mode refusal

Replay decoded ITF traces from `odin/containerops/replay/` through the public production procedures of `odin/containerops` and compare decisions, status, prune authorization, opener authorization and exit codes at every step.

Verify failure controls with isolated source mutants compiled in temporary copies under `$RAVEN_RUN_DIR` and removed afterward.

* Mutant bypassing the read-only guard (`!reclaim_requested`)
* Mutant bypassing the `--keep-storage` help probe guard
* Mutant allowing `--yes` to succeed without a pinned installer
* Mutant allowing conflicting setup mode flags

Each mutant must fail the corresponding witness replay while the unmodified production package passes every witness.

## Verification and acceptance plan

Add `verify:container-ops` to `mise.toml` and append it once to `tasks.test.depends`, preserving all existing tasks and counts. The gate runs under `.raven/raven builds run` using isolated temp directories resolved via `python3 -B scripts/odin_paths.py` and `mktemp -d "$root/run.XXXXXXXX"`.

1. Package boundaries via `.agents/skills/odin-package-design/scripts/deps.py` confirming `odin/containerops` and `odin/containerops/replay` forbid `odin/cmd`, `odin/storagecli`, `odin/containercli`, `odin/containerregistry/store`, `odin/aicli`, `odin/adapter` and `odin/runhost`, and confirming `odin/cmd/noko` requires `odin/containerops`. `odin/containerops` also forbids `vendor`, while the replay requires `vendor/raven/quint-odin` and forbids `vendor/miko` and `vendor/soko`. `deps.py` names repository directories only, so the gate inspects imports to forbid `core:os`, `core:sys` and `core:c` in the package and `core:sys` and `core:c` in the replay, which needs `core:os` for its exit status.
2. Lean proof check via `.raven/raven lean prove odin/containerops/proofs/ContainerOps.lean` with placeholder and axiom rejection.
3. Quint typecheck, deterministic witness export, Odin production replay and targeted mutant failure controls.
4. Checked (`-o:none`) and optimized (`-o:speed`) `odin test` runs with `-vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` for `odin/containerops` and `odin/cmd/noko`.
5. Real CLI integration tests in `tests/container_ops/` executing both debug and speed `noko` binaries against isolated private `$HOME/.noko` fixtures and local recording stub runners (Docker and Podman) with no live endpoints, external runtimes, credentials or host configuration.
   * Register real profiles through `noko sandbox container register` and `default`, then run `noko storage container` in JSON and text modes.
   * Assert read-only mode never invokes `builder prune`.
   * Assert `--reclaim` runs `builder prune --help` before `builder prune --force --keep-storage <N>MiB`, re-measures capacity and exits non-zero when unsupported, missing budget or unavailable target.
   * Assert `Apple_Not_Admitted` profiles emit honest diagnostics, run no Apple binary and exit non-zero on `--reclaim`.
   * Assert low capacity exits `3` after emitting the full report.
   * Assert layered user config, project config and env var precedence plus refusal of symlinked or unsafe config files.
   * Assert `noko setup container` output for default, `--dry-run`, `--print-script`, `--output json`, `--yes` refusal (exit `1`), conflicting mode flags (exit `2`) and absence of `$HOME/.noko`.
   * Assert `noko storage --help`, `noko storage compact` and `noko sandbox container` remain unaffected.

The workflow verification step owns `git diff --check HEAD`, the scoped inventory check and `mise run --jobs 1 --continue-on-error verify:container-ops ::: verify:container-registry ::: verify:storage-soko ::: verify:storage-compact ::: verify:packages ::: verify:discovery`. Full aggregate `mise run test` follows in the joined checkout.
