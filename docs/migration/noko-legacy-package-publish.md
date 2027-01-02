# Local Git package registry publication

This design specifies the migration of `Cli.package.publish` from Rust revision `a5e62e1a` into Odin on top of candidate `87cbcbec`. Wait for an independent Neon review approval before writing source code.

## Scope and historical anchors

Historical Rust references live at commit `a5e62e1a`.

* `a5e62e1a:src/commands/work/package/publish.rs` defines `Command::publish` and `NoPullRequest`.
* `a5e62e1a:crates/core/noko-pkg/src/publish.rs` defines `PublishMode`, `PublishRequest`, `PublishRecord`, and `publish_local_registry_with_resolver`.
* `a5e62e1a:crates/core/noko-pkg/src/publish/local.rs` stages package files, writes `registry/<key>.json`, updates `registry-index.json`, and rolls back on failure.
* `a5e62e1a:crates/core/noko-pkg/src/publish/local_git.rs` checks branch names and working tree cleanliness, checks out the target branch, commits the published paths with hooks disabled, and pushes only to local filesystem origins.
* `a5e62e1a:crates/core/noko-pkg/src/index.rs` defines `PublicationRecord` with camelCase JSON fields `packageName`, `registryId`, `sourcePath`, and `checksum`.

Current Odin anchors live in the existing package subsystem.

* `odin/cmd/noko/main.odin` already routes `noko package publish` and `noko workflow package publish` to `pkgcli.process_main` through `pkgcli.claims`. Leave `odin/cmd/noko/main.odin` untouched.
* `odin/pkgcli/parse.odin` currently lists `"publish"` inside `unavailable`.
* `odin/pkgcli/run_darwin.odin` dispatches each `Verb`.
* `odin/pkgcli/publish_darwin.odin` and `odin/pkgview/publish.odin` handle atomic staged file publication.
* `odin/pkgcli/capture_darwin.odin` owns `validate_package` with descriptor pinning and double-read verification.
* `odin/pkgcli/discovery_darwin.odin` owns `read_config` for `.noko/workflow-packages/registries.json` and legacy `.riela/workflow-packages/registries.json`.
* `odin/pkgindex/index.odin` owns `filesystem_key` and index naming rules.
* `odin/pkgregistry/registry.odin` owns `Row`, `valid_branch`, `github_parts`, `select_rows`, and `problem`.
* `odin/pkgcli/index_darwin.odin` owns `generate_index` for `registry-index.json`.

## Blocking scope finding for existing pkgcli tests

`odin/pkgcli/pkgcli_darwin_test.odin` contains `"publish"` inside `unavailable_verbs_are_claimed_and_refused`. Both `tests/local_package_contracts/gate.sh` and `tests/package_lifecycle/gate.sh` run `odin test odin/pkgcli` and assert `Finished 7 tests`. Once `"publish"` leaves `unavailable` in `odin/pkgcli/parse.odin`, that existing test fails because `run({"publish", "x"}, "/", "")` no longer returns `"package: unsupported package operation: publish"`.

Do not work around this by faking an unsupported-operation message inside `run_publish`. Keep `pkgcli` at 7 tests by adding no new `@(test)` procedures in `odin/pkgcli`, and report `odin/pkgcli/pkgcli_darwin_test.odin` as a required scope addition to the coordinator so `"publish"` can be removed from `unavailable_verbs_are_claimed_and_refused` alongside the matching update in `tests/package_lifecycle/cli.py`. All remaining 8 unavailable verbs stay tested unchanged.

## Command contract

Support both routes through `pkgcli` with identical behavior.

```text
noko package publish SOURCE [--registry ID_OR_URL] [--registry-local-path PATH] [--package-id NAME] [--branch NAME] [--dry-run] [--yes] [--create-pr] [--pr-base NAME]
noko workflow package publish SOURCE [--registry ID_OR_URL] [--registry-local-path PATH] [--package-id NAME] [--branch NAME] [--dry-run] [--yes] [--create-pr] [--pr-base NAME]
```

* Update `USAGE` in `odin/pkgcli/parse.odin` to include `publish`. Keep `--help` and `-h` exiting 0 with `USAGE` on stdout.
* Return exit code 2 before any I/O on unknown options, short unknown options, duplicate options, missing option values, or boolean flags given a value with `=`.
* Return exit code 1 with empty stdout and `package: <message>\n` on stderr for semantic validation and execution failures.
* Require exactly one positional operand `SOURCE`.
* Refuse `--pr-base` whenever `--create-pr` is absent with `--pr-base requires --create-pr`.
* Fail closed on `--create-pr` without `--dry-run` with `live pull request creation is deferred`, matching legacy `NoPullRequest` without contacting external services or writing any file.
* Require `--dry-run` or `--yes` before publication with `publication requires --dry-run, --yes or --force`.
* Validate the effective branch before any write. Use `--pr-base` defaulting to `main` when `--create-pr` is set, and `--branch` defaulting to `main` otherwise. Reject empty names, leading `-`, `..`, control bytes, invalid git ref components, or bytes outside ASCII alphanumeric, `/`, `-`, `_`, and `.`.
* Resolve `SOURCE` with `typed_path` and validate it with `validate_package` (no symlinks, valid root manifest, verified `noko-pkg-sha256-v1` digest, unchanged across double read).
* When `--package-id` is set, require exact equality with the validated manifest `name`, else refuse with `package ID does not match the manifest`.
* Resolve registry selection from `--registry` defaulting to `local` against `read_config(cwd)`. If the selector contains `://`, select through `pkgregistry.select_rows`. Otherwise find the exact `entry.id == selector` match in config. Use the matched `entry.id` or the selector as `registryId`, validate `registryId` with `pkgview.valid_registry_id`, and keep optional `registryUrl` as inert metadata.
* Resolve `registryRoot` from `--registry-local-path` via `typed_path` when supplied. Otherwise join `cwd` with the selected row's `localPath`. If neither is present, refuse with `registry has no local path; use --registry-local-path or configure localPath`.
* Build `PublicationRecord` with `packageName`, `registryId`, `sourcePath` equal to `packages/<filesystem_key(packageName)>`, and lowercase `sha256:...` `checksum`.
* On `--dry-run` (including `--dry-run --create-pr` and `--dry-run --create-pr --pr-base`), perform all validation above, write nothing to the registry, invoke no git process, print the compact JSON `PublicationRecord` plus LF to stdout, and exit 0.

```json
{"packageName":"sample","registryId":"local","sourcePath":"packages/sample","checksum":"sha256:..."}
```

## Package boundaries and ownership

Follow `odin-package-design` to separate pure admission and commit decisions from filesystem and process effects.

### Pure policy package `odin/pkgpublish`

* Package name `pkgpublish`.
* Allowed imports are Odin `core:*`, `odin/pkgview`, `odin/pkgindex`, and `odin/pkgregistry`.
* Forbidden imports are `odin/pkgcli`, `odin/cmd`, `odin/pkgpublish/local`, and `vendor`.
* Owns typed structs and pure procedures for option validation, mode selection (`Direct`, `Pull_Request`), branch validation, registry target selection, `Publication_Record` construction, local push destination classification (`file:///...` or safe relative/absolute local path with no control bytes or remote scheme), and the single commit decision `decide_commit`.
* All string outputs either borrow inputs or take an explicit `allocator := context.allocator` with clear cleanup. Never use Odin reserved words `foreign` or `distinct` as identifiers. Keep signed indices bounds-checked before unsigned conversions.

### Local filesystem and Git adapter `odin/pkgpublish/local`

* Package name `pkgpublish_local` (distinct from any other `local` package at link time, imported by consumers with an explicit alias).
* Platform-scoped (`#+build darwin`).
* Allowed imports are Odin `core:*`, `odin/pkgpublish`, `odin/pkgview`, `odin/pkgindex`, and `odin/pkgregistry`.
* Forbidden imports are `odin/pkgcli`, `odin/cmd`, and `vendor`.
* Owns descriptor-pinned registry locking (`flock` on `registryRoot`), safe directory staging, VCS directory exclusion (`.git`, `.hg`, `.svn` omitted from distributed copy), atomic swap and full rollback on failure, and local `git` subprocess execution.
* Runs `git` with explicit argv vectors and no shell. Forces `core.hooksPath=/dev/null` on commit, sets `GIT_TERMINAL_PROMPT=0` so git never prompts for credentials, guards short reads and zero progress on pipes, and reaps every child process on all paths.

### CLI wiring in `odin/pkgcli`

* `odin/pkgcli/parse.odin` removes `"publish"` from `unavailable`, adds `"publish"` to `claims`, adds `Publish` to `Verb`, maps `"publish"` to `.Publish` in `parse_command`, excludes `.Publish` from `case "output"` so `--output` exits 2, allows `--registry` on `.Publish`, parses the remaining 7 publish flags (`--registry-local-path`, `--package-id`, `--branch`, `--dry-run`, `--yes`, `--create-pr`, `--pr-base`), and updates `USAGE`.
* `odin/pkgcli/run_darwin.odin` adds `case .Publish: return run_publish(c, root)` in `execute`.
* `odin/pkgcli/publish_cmd_darwin.odin` composes `validate_package`, `read_config`, `pkgpublish` admission and commit decisions, `pkgpublish_local` staging, pinned-descriptor index publication and git commit, `generate_index`, and JSON stdout formatting.
* Keep all internal helpers `@(private)` so the existing `probe_private` gate stays intact.

## Live publication and safety invariant

Live publication (`--yes`, not `--dry-run`, not `--create-pr`) must preserve the registry on every failure path.

1. Open `registryRoot` without following links, verify ownership and safe parent permissions, and verify `registryRoot` is not inside `SOURCE` and `SOURCE` is not inside `registryRoot`. Acquire a non-blocking exclusive writer `flock` on that pinned `registryRoot` descriptor and keep it held until publication completes. Do not call `open_target` on `registryRoot` while this lock is held because Darwin `flock` is per open file description and reopening `registryRoot` would fail with `EWOULDBLOCK`.
2. Inspect `registryRoot/.git` with `SYMLINK_NOFOLLOW`. Absence means a plain local directory registry. A regular file or symlink is refused. A directory enables local Git publication.
3. When local Git publication is enabled, run `git -C <registryRoot> status --porcelain`. Any non-empty output refuses immediately with `registry checkout has uncommitted changes` before any file creation or checkout. Then check `refs/heads/<branch>` and run `git -C <registryRoot> checkout [-b] <branch>`.
4. Re-validate `SOURCE` and check that neither `packages/<key>` nor `registry/<key>.json` already exists. Refuse collisions without modifying existing files or `registry-index.json` (matching legacy CLI `force: false`).
5. Ensure `packages/` and `registry/` exist with private creation tracking so newly created empty directories are unwound on rollback. Stage the source package tree into a private temporary directory under `packages/` excluding `.git`, `.hg`, and `.svn`, copying only regular files and directories without following symlinks and preserving executable bits. Re-read and verify the staged copy digest matches the captured source digest.
6. Stage `registry/<key>.json` (canonical `PublicationRecord` JSON) in a private temporary file under `registry/` and flush it with `fsync`. Snapshot any existing `registry-index.json` bytes for rollback. Re-check source evidence so any mutation during staging sets `capturedDigest != currentDigest`.
7. Call `pkgpublish.decide_commit`. Only `.Commit` authorizes publishing. Rename the staged package into `packages/<key>` with exclusive no-replace rename (`RENAME_EXCL`), `fsync` `packages/`, publish `registry/<key>.json` exclusively from its staged file, and `fsync` `registry/`. Once `packages/<key>` is in place at its final non-dot-prefixed path, run `generate_index` over `registryRoot` so the newly published package is included in `registry-index.json`. Atomically publish `registry-index.json` directly through the already-pinned `registryRoot` descriptor using a private temporary file under `registryRoot`, `fsync` of that file, atomic rename onto `registry-index.json`, and `fsync` of `registryRoot` (without calling `open_target` or `commit_write`). On any failure during rename, `generate_index`, or index publication, restore the prior `registry-index.json` (or unlink it if it did not exist), remove only newly created `registry/<key>.json` and `packages/<key>` after identity checks, remove tracked staging entries, and remove only empty directories created by this attempt.
8. When local Git publication is enabled, run `git -C <registryRoot> add -A -- packages/<key> registry/<key>.json registry-index.json`, `git -C <registryRoot> -c core.hooksPath=/dev/null commit -m "Publish <key>"`, and `git -C <registryRoot> rev-parse HEAD`. Inspect `git -C <registryRoot> remote get-url --push --all origin` (falling back to configured `registryUrl` when no origin exists). Push with `git -C <registryRoot> push --no-verify <dest> HEAD:refs/heads/<branch>` only when `pkgpublish.is_local_push_destination` returns true. Never contact remote URLs.
9. Write compact JSON `PublicationRecord` plus LF to stdout and exit 0.

## Formal verification and mutation controls

### Lean proof `odin/pkgpublish/proofs/Publish.lean`

Model the pure admission and commit decision `decide` over `Attempt` fields (`prBaseWithoutCreatePr`, `createPr`, `dryRun`, `confirmed`, `validBranch`, `packageIdMatch`, `validRegistryId`, `hasLocalPath`, `sourceValid`, `capturedDigest`, `currentDigest`, `dirtyCheckout`, `destinationExists`, `staged`, `flushed`).

Prove the following theorems without `sorry`, custom axioms, or warnings.

* `committed_iff_admitted` shows `decide a = .commit ↔ Admitted a`.
* `dry_run_never_commits` shows `a.dryRun = true → decide a ≠ .commit`.
* `deferred_pr_never_commits` shows `a.createPr = true ∧ a.dryRun = false → decide a ≠ .commit`.
* `dirty_checkout_never_commits` shows `a.dirtyCheckout = true → decide a ≠ .commit`.
* `stale_source_never_commits` shows `a.capturedDigest ≠ a.currentDigest → decide a ≠ .commit`.
* `invalid_options_never_commit` shows option and identity mismatches never authorize `.commit`.
* `refusals_preserve_registry` shows any sequence of attempts where `decide a ≠ .commit` leaves the published registry state and write counter unchanged.

State in the proof header that Odin compilation, filesystem syscalls, SHA-256 hashing, and `git` process execution remain native verification obligations.

### Quint model `odin/pkgpublish/model.qnt` and replay

Model the state transitions (`capture`, `stage`, `flush`, `mutate_source`, `dirty_repo`, `clean_repo`, `occupy_dest`, `publish`) and state invariants (`outcome != "Commit"` preserves registry state and write count, `outcome == "Commit"` implies not dry-run, not dirty, not stale, and staged plus flushed). Avoid Quint builtins `head`, `next`, and `item`, and place no `val` bindings after effects.

Include deterministic witness runs for `successTest`, `dryRunTest`, `dryRunPrTest`, `deferredPrTest`, `prBaseOnlyTest`, `dirtyCheckoutTest`, `staleSourceTest`, `missingConfirmTest`, `packageIdMismatchTest`, `destinationExistsTest`, and `interruptedStageTest`.

Add an independent replay runner in `odin/pkgpublish/replay` importing `odin/pkgpublish` and `vendor/raven/quint-odin`. Replay every exported ITF trace through production `pkgpublish.decide_commit`. Compile at least one mutant (such as `-define:PUBLISH_MUTANT=dirty` bypassing the dirty-checkout check and `-define:PUBLISH_MUTANT=stale` bypassing the stale-source check) and assert that replay catches each mutant with exit code 1 and `STATE_MISMATCH`.

## Test and gate plan

Add `verify:package-publish` in `mise.toml` and append it once to `tasks.test.depends`. Do not modify unrelated tasks.

`verify:package-publish` depends on `["noko:raven", "verify:packages", "build:hako-sqlite"]` and runs under `.raven/raven builds run -- sh -e -c` using `tests/package_publish/gate.sh` and `tests/package_publish/cli.py`.

1. Verify package dependency boundaries with `.agents/skills/odin-package-design/scripts/deps.py` for `odin/pkgpublish`, `odin/pkgpublish/local`, `odin/pkgpublish/replay`, and `odin/pkgcli`.
2. Check production sources in `odin/pkgpublish` and `odin/pkgcli` contain no hardcoded fixture answers.
3. Run `.raven/raven lean prove odin/pkgpublish/proofs/Publish.lean`.
4. Run `.raven/raven quint check`, `quint run --invariant=inv --max-samples=1000 --max-steps=16 --seed=12345 --backend rust`, `quint test` ITF export, production replay, and mutant failure checks.
5. Run counted vetted Odin tests in both `-o:none` and `-o:speed` with `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` for `odin/pkgpublish` and `odin/pkgpublish/local`, plus an independent public consumer in `tests/package_publish/consumer`.
6. Build real `odin/cmd/noko` in both `-o:none` and `-o:speed` and run `tests/package_publish/cli.py` against private synthetic local Git registries under `$RAVEN_RUN_DIR`.
   * Verify both `noko package publish` and `noko workflow package publish` routes.
   * Verify `--dry-run`, `--dry-run --create-pr --pr-base release`, `--yes` direct commit, `--yes --branch feature/pub`, `--registry` config `localPath` resolution, local `file://` bare origin push, and non-local `https://github.com/example/registry` origin (commits locally without network).
   * Verify VCS metadata (`.git`, `.hg`, `.svn`) inside `SOURCE` is excluded from `packages/<key>`.
   * Verify exact JSON `PublicationRecord` output on stdout.
   * Verify refusal and zero-write invariants on `--pr-base` without `--create-pr`, live `--create-pr`, missing confirmation, `--package-id` mismatch, missing `localPath`, invalid branch, dirty checkout, existing package or record collision, and corrupted source manifest or digest.
7. Update `tests/package_lifecycle/cli.py` to remove `"publish"` from `UNAVAILABLE` and add positive and refusal checks for `publish` through both routes while keeping all other verbs and assertions intact.

## Out-of-scope and deferred parity

* Live pull request creation (`--create-pr` without `--dry-run`) remains explicitly deferred and fails closed, matching legacy `NoPullRequest`.
* Remote Git transport push over network protocols remains out of scope. Only local filesystem origins are pushed.
* Manifestless workflow synthesis and external parent backend resolvers are not claimed as parity in this slice and remain open if needed later.
* Multi-file working-directory projections under `.noko/staging/` are not claimed as parity in this slice.

## Environment and verification ownership

Resolve build roots via `python3 -B scripts/odin_paths.py` before altering `HOME`, and keep all temporary fixtures, git repositories, traces, and binaries under `$RAVEN_RUN_DIR` and `.raven`. Never use network endpoints, real accounts, credentials, or host configuration.

The verification node owns `git diff --check HEAD`, the checkout scope validator, and `mise run --jobs 1 --continue-on-error verify:package-publish ::: verify:local-package-contracts ::: verify:packages ::: verify:package-lifecycle`. The coordinator owns the full `mise run test` aggregate.
